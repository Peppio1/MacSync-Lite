# MacSync-Lite v0.1.0 — Build 1

Prima versione indipendente, destinata al collaudo operativo sul Mac. Richiede macOS 13 o successivo; Universal (Intel e Apple Silicon).

## Funzionalità
- Panoramica compatta, registro persistente dei cicli con esportazione TXT/CSV, impostazioni.
- Configurazione cartelle sorgente e destinazione, drag and drop, rimozione del percorso dalla configurazione senza eliminare file.
- Scansioni separate con riepiloghi cumulativi; la prima scansione destinazione richiede anche i metadati sorgente. Scansioni automatiche e sincronizzazione pianificata per giorni/orario.
- Sincronizzazione incrementale con snapshot SQLite aggiornato a ogni operazione confermata, mirroring opzionale e rettifica locale dei nomi incompatibili su consenso esplicito.
- Rclone su SMB, nessuna scansione completa della destinazione durante la sincronizzazione ordinaria.
- Avvio al login tramite SMAppService; aggiornamenti Sparkle con chiave e feed indipendenti, controllo giornaliero e manuale, installazione su conferma.

## Limiti della prima versione
- Elenchi dettagliati per singolo file e apertura in Finder/app, avvio nascosto al login, rimontaggio automatico delle condivisioni SMB assenti e indicatori di connessione effettivi non ancora completati. Montare manualmente SMB e assicurarsi che VPN e condivisione siano disponibili; il motore blocca le operazioni quando non può confermare le radici. Il recupero dopo rimontaggio allo stesso percorso è stato collaudato in laboratorio.
- Le statistiche archivio rappresentano le ultime scansioni riuscite, non un inventario in tempo reale. La barra mostra velocità media su byte confermati e stime su operazioni pianificate; durante le scansioni non inventa un totale.
- Scansioni di metadati, non confronto hash dei contenuti. Protezione cancellazioni massive e conflitti attiva. Il collaudo su iMac/Windows Server reale resta necessario.

## Installazione
Aprire il DMG, trascinare MacSync-Lite.app in Applicazioni e aprirla. Firma ad hoc, non notarizzato. MacSync originale può restare installato, ma i due motori non devono agire contemporaneamente sulle stesse radici. Prima prova su cartelle dedicate e mantenere backup indipendenti. Attivare il mirroring soltanto dopo la prova.

Gli aggiornamenti firmati richiedono conferma esplicita, backup locale verificato e sospensione delle sincronizzazioni fino al riavvio. La prossima versione dovrà essere pubblicata con numero build superiore e la stessa chiave Sparkle indipendente.

Validazione: workflow 48406300290, commit 0fd0eb70ba65a7654e888d51a6beff81cabcf94f. Test locali e SMB reali in laboratorio, pacchetto Universal, installazione Sparkle e rifiuto pacchetto alterato. Provenienza e checksum negli asset della release.
