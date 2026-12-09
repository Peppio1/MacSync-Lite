# MacSync-Lite v0.1.0 — Build 1

Prima versione indipendente, destinata al collaudo operativo sul Mac. Richiede macOS 13 o successivo; Universal (Intel e Apple Silicon).

## Funzionalità
- Panoramica compatta, registro persistente con esportazione TXT/CSV, impostazioni.
- Cartelle configurabili con drag and drop; rimozione dei percorsi senza eliminare file.
- Scansioni separate con riepiloghi cumulativi; la prima scansione destinazione richiede anche i metadati sorgente. Scansioni automatiche e sincronizzazione pianificata per giorni/orario.
- Sincronizzazione incrementale con snapshot SQLite aggiornato a ogni operazione confermata, mirroring opzionale e rettifica locale dei nomi incompatibili su consenso esplicito.
- Rclone su SMB, nessuna scansione completa della destinazione durante la sincronizzazione ordinaria.
- Dettagli dei singoli file, categorie cliccabili, ricerca e paginazione, apertura in Finder/app predefinita per percorsi ancora disponibili; storico dei cicli.
- Avvio al login tramite SMAppService, avvio nascosto opzionale, esecuzione indipendente dalla finestra e menu nella barra di macOS.
- Controlli di connessione e tentativo di rimontaggio automatico SMB opzionale con credenziali autorizzate da macOS. Nuovo percorso accettato soltanto dopo verifica della stessa identità; le cancellazioni speculari devono essere nuovamente autorizzate in caso di cambio punto di montaggio.
- Aggiornamenti Sparkle con chiave e feed indipendenti, controllo giornaliero e manuale, installazione su conferma.

## Limiti del primo collaudo
- Il rimontaggio automatico richiede VPN, server e credenziali disponibili. Il vero avvio al login e il rimontaggio NetFS con le credenziali dell'utente devono ancora essere collaudati sul suo Mac. Non sostituisce un client VPN.
- Le statistiche archivio rappresentano le ultime scansioni riuscite. La barra mostra velocità media su byte confermati e stime su operazioni pianificate; durante le scansioni non inventa un totale.
- Scansioni di metadati, non confronto hash dei contenuti. Protezione cancellazioni massive e conflitti attiva. Il collaudo su iMac/Windows Server reale resta necessario.

## Installazione
Aprire il DMG, trascinare MacSync-Lite.app in Applicazioni e aprirla. Firma ad hoc, non notarizzato. MacSync originale può restare installato, ma i due motori non devono agire contemporaneamente sulle stesse radici. Prima prova su cartelle dedicate e mantenere backup indipendenti. Attivare il mirroring soltanto dopo la prova.

Gli aggiornamenti firmati richiedono conferma esplicita, backup locale verificato e sospensione delle sincronizzazioni fino al riavvio. La prossima versione dovrà essere pubblicata con numero build superiore e la stessa chiave Sparkle indipendente.

Il pacchetto pubblicato deve provenire dalla validazione 48411116259 del commit 42812ec3474cbe91eb3b60c08ef96003cb9eebd3. Il tag punta al commit di pubblicazione, con codice applicativo e file di compilazione identici al commit collaudato. Provenienza e checksum negli asset della release.
