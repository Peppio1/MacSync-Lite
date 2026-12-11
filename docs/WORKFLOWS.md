# Workflow permanenti

Tre workflow attivi: `validate-lite.yml` (test locali, SMB, confronto read-only con il vecchio motore, pacchetto Universal e Sparkle), `ui-preview-lite.yml` (schermate native), `publish-lite.yml` (firma e pubblicazione autorizzata). Gli YAML storici sono conservati in `docs/workflow-history/`, fuori da Actions, oltre che nei tag originali. Non vengono cancellate release, tag o esecuzioni precedenti.

La validazione legge la versione dal plist. Il workflow di pubblicazione non parte al termine di ogni semplice test: occorre una richiesta esplicita, mediante Run workflow con ID validazione e artifact, oppure un commit del solo file `.github/release-authorization.json` contenente:

```json
{"version":"X.Y.Z","tested_sha":"<SHA esatto>","validation_run":123,"artifact_id":456}
```

Sostituire tutti i valori con quelli reali, solo dopo approvazione del rilascio. Il plist deve avere versione e build superiori all'ultima release, e le note `docs/RELEASE_vX.Y.Z.md` devono esistere prima della validazione. Non riutilizzare un'autorizzazione precedente. Il codice validato deve coincidere con il ramo main eccetto il file di autorizzazione. Controlli invariati: tutti i job riusciti, test Sparkle, digest e provenienza artifact, key pin, firma, sette asset, verifica tag e feed pubblico. Nessun aggiornamento automatico delle release esistenti. Se una pubblicazione si interrompe dopo la creazione della bozza, verificare gli asset prima di qualsiasi finalizzazione; non sovrascrivere una release esistente.

Processo confermato per v0.1.5 Build 6: validazione main 48773292081, artifact 16517619220, SHA testato 6d7b1f6c6aa9cd3c7840d5c2647324a083c7f5ce; autorizzazione c7898c09e3b455654e20aa22c73ec3b3fbd12d12. Firma e pubblicazione 48775655022 riuscite, marker LITE_RELEASE_PUBLIC_VERIFIED v0.1.5. Le modifiche documentali successive non richiedono una nuova release e non devono modificare l'autorizzazione, il tag o gli asset pubblicati.
