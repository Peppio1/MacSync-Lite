# MacSync-Lite v0.1.0 — Build 1

Prima versione indipendente di MacSync-Lite. macOS 13 o successivo, Intel e Apple Silicon.

## Novità per l'utente
- Verifica archivio QUICK manuale o programmata e snapshot SQLite della destinazione.
- Sincronizzazione incrementale, copie e cancellazioni speculari; aggiornamento dello snapshot a ogni operazione confermata.
- Rettifica locale dei nomi incompatibili su consenso esplicito, Rclone su SMB, nessun monitoraggio continuo.
- Aggiornamenti Sparkle firmati con chiave e feed indipendenti; verifica automatica giornaliera e manuale.

## Installazione
Scaricare il DMG, aprirlo e trascinare MacSync-Lite.app in Applicazioni. Firma ad hoc, non notarizzato. MacSync può restare installato; non eseguire i due motori sulle stesse radici. Prima prova su cartelle dedicate e mantenere un backup indipendente.

L'aggiornamento richiede conferma esplicita, backup locale verificato e sospensione delle sincronizzazioni fino al riavvio. La verifica QUICK non confronta i contenuti. Le cancellazioni massive e i conflitti non gestibili restano bloccati. Il collaudo sul vero iMac/server Windows rimane necessario.

Provenienza e risultati del pacchetto effettivamente pubblicato in build-provenance.txt e nel workflow indicato. Nessun pacchetto con chiave di laboratorio può essere pubblicato.
