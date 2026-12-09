# MacSync-Lite v0.1.0 — Build 1

Prima versione di MacSync-Lite, indipendente da MacSync. macOS 13 o successivo, Intel e Apple Silicon.

- Verifica archivio QUICK, manuale o programmata, con snapshot SQLite della destinazione.
- Sincronizzazione manuale o programmata: scansione locale, confronto con snapshot, copia/modifica/eliminazione e aggiornamento persistente per singola operazione confermata.
- Rettifica locale dei nomi incompatibili su consenso esplicito.
- Trasferimenti Rclone su SMB, protezioni essenziali, nessun FSEvents o coda eventi.
- Installabile insieme a MacSync; non eseguire entrambi sulle stesse radici.

## Installazione
Scaricare il DMG, aprirlo e trascinare MacSync-Lite.app in Applicazioni. Il pacchetto è firmato ad hoc e non notarizzato; macOS può richiedere autorizzazione esplicita in Privacy e sicurezza. Aggiornamento automatico non ancora presente. Conservare un backup indipendente; provare inizialmente con cartelle di test, senza attivare cancellazioni su archivi reali prima del collaudo operativo.

## Validazione
Workflow 48344894861, commit 2125f1691a4b8632536c467b041fc68260dcd044: 13 test locali e 2 test SMB effettivi superati, zero fallimenti. Verificata ripresa dopo disconnessione e rimontaggio della stessa condivisione, senza nuova scansione completa. ZIP e DMG Universal verificati. Non eseguiti benchmark estesi o collaudo sul vero iMac/server Windows. Verifica basata su metadati, non hash. Cancellazioni massive, alias ambigui e cambi di tipo sono bloccati per sicurezza. Nessun aggiornamento automatico.

Artefatto originale 16305651527, SHA256 archivio 18ee8d9c26ec6b4e94e800f0ac022c5dbd9a5b4785446fb5a2a0fef2822e2685.
