#!/bin/bash
set -e
set -o pipefail

# Le policy Bitnami possono consentire la porta dell'app ma NON la porta inbound
# del proxy. Aggiungi un permesso mirato solo se una policy del chart isola già
# in ingresso i Pod; non creare il primo isolamento di un Pod altrimenti aperto.
consenti_proxy() {
  local policy=$1 sorgente=$2 tipi dst src
  tipi=$(minikube kubectl -- get "networkpolicy/$policy" --ignore-not-found -o jsonpath='{.spec.policyTypes[*]}')
  [[ " $tipi " == *' Ingress '* ]] || return 0
  dst=$(minikube kubectl -- get "networkpolicy/$policy" -o jsonpath='{.spec.podSelector}')
  src=$(kminikube kubectl -- get "$sorgente" -o jsonpath='{.spec.selector}')
  if [[ -z $dst || $dst == '{}' || -z $src || $src == '{}' ]]; then
    echo "Selettore mancante per $policy o $sorgente: non apro la porta 4143." >&2
    return 1
  fi
  minikube kubectl -- apply -f - <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${policy}-ingresso-linkerd
  namespace: ${NS}
spec:
  podSelector: ${dst}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: ${src}
      ports:
        - {protocol: TCP, port: 4143}
YAML
}

echo "Nel prossimo comando sarà richiesta il client secret, immettere quello salvato nel passo precedente"

#Creazione secret kubernetes
read -r -p 'Client secret Keycloak: ' KC_CLIENT_SECRET
printf '\n'
COOKIE_SECRET="$(openssl rand -hex 16)"
COOKIE_SECRET_B64="$(printf '%s' "$COOKIE_SECRET" | base64 -w0)"
MINIKUBE_IP="$(minikube ip)" || exit 1
TRAEFIK_NODE_PORT="$(minikube kubectl -- get service traefik -n progetto \
  -o jsonpath='{.spec.ports[?(@.name=="web")].nodePort}')" || exit 1
if [[ -z "$TRAEFIK_NODE_PORT" ]]; then
  echo "Impossibile determinare la porta NodePort HTTP assegnata a Traefik" >&2
  exit 1
fi
KEYCLOAK_ISSUER_URL="http://${MINIKUBE_IP}:${TRAEFIK_NODE_PORT}/realms/progetto"

minikube kubectl -- apply -f - <<YAML || exit 1
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: keycloak-minikube-ip
  namespace: progetto
spec:
  entryPoints:
    - web
  routes:
    - match: Host(\`${MINIKUBE_IP}\`)
      kind: Rule
      services:
        - name: mio-keycloak
          port: 80
          nativeLB: true
YAML

minikube kubectl -- create secret generic mio-oauth2-keycloak \
  -n progetto \
  --from-literal=client-id='oauth2-proxy' \
  --from-literal=client-secret="$KC_CLIENT_SECRET" \
  --from-literal=cookie-secret="$COOKIE_SECRET_B64" \
  --dry-run=client -o yaml | minikube kubectl -- apply -f - || exit 1

unset KC_CLIENT_SECRET COOKIE_SECRET COOKIE_SECRET_B64

echo -e "\033[32mCREAZIONE SECRET AVVENUTA CON SUCCESSO\033[0m"

#Preparazione valori Helm
cat > oauth2-keycloak-values.yaml <<EOF
config:
  existingSecret: mio-oauth2-keycloak

extraArgs:
  provider: "keycloak-oidc"
  oidc-issuer-url: "${KEYCLOAK_ISSUER_URL}"
  redirect-url: "http://localhost:8081/oauth2/callback"
  skip-provider-button: "true"
  reverse-proxy: "true"
  cookie-secure: "false"
  whitelist-domain: "localhost:8081"
  set-xauthrequest: "true"
EOF

echo -e "\033[32mMIDIFICA YAML DEL SECRET AVVENUTA CON SUCCESSO\033[0m"

#Installazione Oauth2-proxy
helm repo add oauth2-proxy https://oauth2-proxy.github.io/manifests || exit 1
helm repo update || exit 1
helm upgrade --install mio-oauth2 oauth2-proxy/oauth2-proxy \
  -n progetto \
  -f oauth2-keycloak-values.yaml || exit 1

echo -e "\033[32mINSTALLAZIONE OAUTH2-PROXY AVVENUTA CON SUCCESSO\033[0m"


#Installazione linkerd tramite guida ufficiale https://linkerd.io/docs/getting-started/
# Setting LINKERD2_VERSION sets the version to install.
# If unset, you'll get the latest available edge version.
export LINKERD2_VERSION=edge-26.10.1
curl --proto '=https' --tlsv1.2 -sSfL https://run.linkerd.io/install-edge | sh || exit 1
LINKERD_BIN="$HOME/.linkerd2/bin"
export PATH="$LINKERD_BIN:$PATH"
touch "$HOME/.bashrc"
if ! grep -Fqx 'export PATH="$HOME/.linkerd2/bin:$PATH"' "$HOME/.bashrc"; then
  printf '\n%s\n' 'export PATH="$HOME/.linkerd2/bin:$PATH"' >> "$HOME/.bashrc"
fi
#Isntallazione Gatewai API GRD

minikube kubectl -- apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.5.1/standard-install.yaml || exit 1

#Controllo installazione linkerd version
#controllo che il sistema possa installare linkerd: 
linkerd check --pre || exit 1
linkerd install --crds | minikube kubectl -- apply -f - || exit 1
linkerd install | minikube kubectl -- apply -f - || exit 1
linkerd viz install | minikube kubectl -- apply -f - || exit 1

#Controllo linkerd funzioni: 
linkerd check || exit 1

echo -e "\033[32mINSTALLAZIONE LINKERD AVVENUTA CON SUCCESSO\033[0m"



minikube kubectl -- annotate service/mio-keycloak-postgresql config.linkerd.io/opaque-ports=5432 -n progetto --overwrite
consenti_proxy mio-keycloak-postgresql statefulset/mio-keycloak        # Keycloak -> PostgreSQL
consenti_proxy mio-keycloak deployment/traefik                           # Traefik -> Keycloak (issuer OIDC)
consenti_proxy mio-apache deployment/traefik

minikube kubectl -- rollout restart statefulset/mio-keycloak-postgresql -n progetto
minikube kubectl -- rollout status statefulset/mio-keycloak-postgresql -n progetto --timeout=300s || exit 1

minikube kubectl -- rollout restart statefulset/mio-keycloak -n progetto
minikube kubectl -- rollout status statefulset/mio-keycloak -n progetto --timeout=180s || exit 



#Mashing di apache
minikube kubectl -- get deploy mio-apache -n progetto -o yaml \
  | linkerd --linkerd-namespace linkerd inject - \
  | minikube kubectl -- apply -f - || exit 1

minikube kubectl -- rollout restart deployment/mio-apache -n progetto
minikube kubectl -- rollout status deployment/mio-apache -n progetto || exit 1

echo -e "\033[32mINIEZIONE DI APACHE IN LINKERD AVVENUTA CON SUCCESSO\033[0m"

#Mashing Oauth2-Proxy
minikube kubectl -- get deployment mio-oauth2-oauth2-proxy -n progetto -o yaml \
  | linkerd --linkerd-namespace linkerd inject - \
  | minikube kubectl -- apply -f - || exit 1

minikube kubectl -- rollout restart deployment/mio-oauth2-oauth2-proxy -n progetto
minikube kubectl -- rollout status deployment/mio-oauth2-oauth2-proxy -n progetto --timeout=180s || exit 1

echo -e "\033[32mINIEZIONE DI OAUTH2-PROXY IN LINKERD AVVENUTA CON SUCCESSO\033[0m"


#Mashing treafik
minikube kubectl -- get deployment traefik -n progetto -o yaml \
  | linkerd --linkerd-namespace linkerd inject - \
  | minikube kubectl -- apply -f - || exit 1

minikube kubectl -- rollout restart deployment/traefik -n progetto
minikube kubectl -- rollout status deployment/traefik -n progetto --timeout=180s || exit 1

echo -e "\033[32mINIEZIONE DI TRAEFIK IN LINKERD AVVENUTA CON SUCCESSO\033[0m"

#Mashing maria-db
minikube kubectl -- get statefulset mio-mariadb -n progetto -o yaml \
  | linkerd --linkerd-namespace linkerd inject - \
  | minikube kubectl -- apply -f - || exit 1

minikube kubectl -- rollout restart statefulset/mio-mariadb -n progetto
minikube kubectl -- rollout status statefulset/mio-mariadb -n progetto --timeout=300s || exit 1

echo -e "\033[32mINIEZIONE DI MARIA-DB IN LINKERD AVVENUTA CON SUCCESSO\033[0m"

#Mashing postgress
minikube kubectl -- get statefulset mio-keycloak-postgresql -n progetto -o yaml \
  | linkerd --linkerd-namespace linkerd inject - \
  | minikube kubectl -- apply -f - || exit 1

minikube kubectl -- rollout restart statefulset/mio-keycloak-postgresql -n progetto
minikube kubectl -- rollout status statefulset/mio-keycloak-postgresql -n progetto --timeout=300s || exit 1

echo -e "\033[32mINIEZIONE DI POSTGRESS IN LINKERD AVVENUTA CON SUCCESSO\033[0m"

# Escludi PostgreSQL dal proxy in uscita prima di applicare l'iniezione:
# l'aggiornamento del template avvia subito il rollout del StatefulSet.
minikube kubectl -- patch statefulset mio-keycloak -n progetto --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"config.linkerd\u002eio/skip-outbound-ports":"5432"}}}}}' || exit 1

# Keycloak deve avere l'esclusione già presente quando viene iniettato e riavviato.
minikube kubectl -- get statefulset mio-keycloak -n progetto -o yaml \
  | linkerd --linkerd-namespace linkerd inject - \
  | minikube kubectl -- apply -f - || exit 1



echo -e "\033[32mINIEZIONE DI KEYCLOACK IN LINKERD AVVENUTA CON SUCCESSO\033[0m"
