Lo script applica a Keycloak l'annotazione Linkerd
`config.linkerd.io/skip-outbound-ports: "5432"` prima di iniettare il sidecar:
in questo modo le connessioni PostgreSQL non vengono intercettate dal proxy
in uscita. Al termine, verificare che l'annotazione sia sul pod e che entrambi
i pod siano pronti:

```sh
minikube kubectl -- get pod mio-keycloak-0 mio-keycloak-postgresql-0 -n progetto \
  -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready,SKIP-DB-PROXY:.metadata.annotations.config\\.linkerd\\.io/skip-outbound-ports
```

Le differenze tra lo script originale `installaProgettoDue.sh` e la versione
aggiornata `installaProgettoDue-web.sh` sono descritte in
[comparazione-script.md](./comparazione-script.md).