# MacSync-Lite

**Sincronizzazione unidirezionale, incrementale e programmabile per macOS.**

MacSync-Lite è una variante indipendente di [MacSync](https://github.com/Peppio1/MacSync-Public), progettata per sincronizzare cartelle locali con altre cartelle locali, dischi esterni e condivisioni di rete SMB, riducendo le scansioni ripetute della destinazione.

Anziché rileggere l'intero archivio remoto a ogni sincronizzazione, conserva un inventario locale (snapshot SQLite) della destinazione, aggiornato a ogni operazione confermata. È pensato in particolare per archivi di grandi dimensioni e collegamenti di rete nei quali una scansione completa può essere lenta.

## Download

[![Scarica MacSync-Lite v0.1.5 per macOS](https://img.shields.io/badge/Scarica%20MacSync--Lite-v0.1.5%20DMG-1671C5?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/Peppio1/MacSync-Lite/releases/download/v0.1.5/MacSync-Lite-v0.1.5-universal.dmg)

**[Scarica direttamente il DMG Universal (76,3 MB)](https://github.com/Peppio1/MacSync-Lite/releases/download/v0.1.5/MacSync-Lite-v0.1.5-universal.dmg)**

[Ultima release disponibile](https://github.com/Peppio1/MacSync-Lite/releases/latest) · [Archivio ZIP](https://github.com/Peppio1/MacSync-Lite/releases/download/v0.1.5/MacSync-Lite-v0.1.5-universal.zip) · [Checksum SHA-256](https://github.com/Peppio1/MacSync-Lite/releases/download/v0.1.5/SHA256SUMS) · [Note di rilascio](https://github.com/Peppio1/MacSync-Lite/releases/tag/v0.1.5)

| Requisito | Compatibilità |
| --- | --- |
| Sistema operativo | macOS 13 Ventura o successivo |
| Processore | Apple Silicon e Intel (Universal) |
| Sorgenti | Cartelle locali |
| Destinazioni | Cartelle locali, volumi esterni e condivisioni SMB |
| Versione pubblicata | v0.1.5 — Build 6 — pubblicata l'11 dicembre 2026 |

> **Aggiornamento:** usa Impostazioni → Aggiornamenti. È consigliata una nuova scansione destinazione per aggiornare inventario e capacità stimata; obbligatoria se non ancora inizializzata.

## Novità della v0.1.5

- Rclone raggruppa i nuovi file in lotti fino a 32 file / 128 MiB; gli aggiornamenti di file esistenti restano individuali.
- Journal persistente e recupero mirato dei trasferimenti interrotti; isolamento degli errori e pulizia prudente dei temporanei locali verificati.
- Coordinamento automatico delle pianificazioni nello stesso giorno (attivo di default): scansione destinazione, quindi sincronizzazione con scansione sorgenti; nessun secondo avvio automatico all'orario originale. Scansione fallita o annullata: ciclo concatenato sospeso.
- Mantiene le esclusioni di `.DS_Store` e `._*`, le protezioni per spostamenti, la velocità media e Rclone per tutte le destinazioni.
- Validazione finale locale, SMB di laboratorio, migrazioni da v0.1.3/v0.1.4, UI e Sparkle completata. Benchmark finale su 24 file da 64 KiB: circa 14,22× locale e 2,64× SMB loopback rispetto al percorso individuale; non rappresenta le prestazioni sulla VPN aziendale.

[Note v0.1.5](docs/RELEASE_v0.1.5.md) · [Note v0.1.4](docs/RELEASE_v0.1.4.md) · [Note v0.1.3](docs/RELEASE_v0.1.3.md)

## Funzionalità principali

- **Sincronizzazione incrementale:** copia dei nuovi file e aggiornamento di quelli modificati, con creazione delle cartelle mancanti.
- **Snapshot persistente:** inventario SQLite della destinazione, aggiornato a ogni operazione confermata; nessuna scansione completa della destinazione durante la sincronizzazione ordinaria.
- **Mirroring attivo di default, disattivabile:** eliminazione dalla destinazione dei file e delle cartelle non più presenti nella sorgente, con protezioni contro cancellazioni massive, conflitti e destinazioni non riconosciute.
- **Più coppie di cartelle:** le coppie incomplete non impediscono le scansioni indipendenti; percorsi indipendenti, selezionabili anche tramite trascinamento (drag and drop).
- **Scansioni separate:** conteggi cumulativi di file, cartelle e dimensione delle sorgenti e delle destinazioni; date delle ultime scansioni riuscite e stima dello spazio libero sulla destinazione.
- **Nomi incompatibili:** rettifica automatica sulla sorgente, con suffissi numerici in caso di collisione; disattivabile.
- **Pianificazione:** sincronizzazione giornaliera o nei giorni della settimana selezionati; scansioni automatiche ogni N giorni. Se cadono nello stesso giorno, il coordinamento (attivo di default) attende l'orario della scansione destinazione e avvia la sincronizzazione solo dopo il suo successo.
- **Monitoraggio delle operazioni:** avanzamento, tempi, velocità effettiva Rclone quando disponibile, velocità media e percorso corrente; stima del tempo residuo quando calcolabile.
- **Registro attività persistente:** riepiloghi e dettagli dei file nuovi, aggiornati, eliminati, rettificati, saltati ed errori; ricerca, paginazione, apertura dei percorsi ancora disponibili nel Finder o nell'app predefinita ed esportazione TXT/CSV dettagliata dei log.
- **Avvio automatico e background:** avvio al login con verifica e riparazione della registrazione, avvio nascosto opzionale e gestione dalla barra dei menu di macOS.
- **Connessioni SMB:** trasferimenti tramite Rclone, anche per volumi locali, controllo dell'identità della destinazione e tentativo opzionale di rimontaggio automatico usando le credenziali autorizzate da macOS.
- **Aggiornamenti integrati:** ricerca automatica giornaliera o manuale, download e installazione tramite Sparkle con conferma, backup preventivo locale e verifica delle firme digitali.

## Come funziona

1. Configura una o più coppie sorgente → destinazione.
2. Avvia la scansione iniziale della destinazione. Al primo avvio, vengono rilevati anche i metadati delle sorgenti necessari per costruire lo snapshot. La scansione rileva la capacità totale e lo spazio disponibile dei volumi di destinazione.
3. Durante le sincronizzazioni successive, MacSync-Lite scansiona le sorgenti locali, rettifica i nomi incompatibili e confronta i risultati con l'inventario della destinazione. Aggiorna i totali sorgente se l'inventario è completo.
4. Verifica preventivamente il piano di trasferimento rispetto alla riserva minima del 15% stimata. Se il piano è compatibile, crea le cartelle e copia o aggiorna i file necessari, prima delle eventuali cancellazioni speculari autorizzate.
5. Aggiorna lo snapshot dopo ciascuna operazione confermata e registra il risultato.
6. Ripeti periodicamente le scansioni complete per verificare l'archivio e rilevare eventuali modifiche esterne.

Una scansione separata delle sorgenti è di sola lettura e può essere effettuata anche quando la destinazione non è disponibile. Le scansioni ordinarie utilizzano metadati e identità dei file, non hash crittografici dei contenuti. Il recupero mirato può confrontare integralmente il contenuto del singolo file dall'esito incerto.

## Interfaccia

L'interfaccia SwiftUI è organizzata in tre schede:

| Scheda | Contenuto |
| --- | --- |
| **Panoramica** | Operazione attuale, avanzamento, ultima sincronizzazione, risultati consultabili, coppie di cartelle e dati cumulativi delle scansioni e spazio libero stimato. |
| **Registro attività** | Storico persistente, filtri, ricerca, dettagli delle operazioni ed esportazione dei log. |
| **Impostazioni** | Pianificazione, sicurezza, avvio automatico, background, riconnessione SMB, aggiornamenti software e azzeramento dati locali. |

## Installazione e primo utilizzo

1. Scarica il DMG dal collegamento in alto.
2. Aprilo e trascina **MacSync-Lite.app** nella cartella Applicazioni.
3. Avvia l'applicazione e concedi gli eventuali permessi di accesso alle cartelle e ai volumi di rete richiesti da macOS.
4. Configura le cartelle e avvia la scansione iniziale.
5. Esegui una prima sincronizzazione manuale su cartelle di prova, con il mirroring disattivato.
6. Verifica i risultati prima di abilitare la pianificazione e le cancellazioni speculari.

L'applicazione è firmata ad hoc ma non notarizzata da Apple. macOS potrebbe richiedere un'autorizzazione al primo avvio; verifica sempre la provenienza del pacchetto ufficiale.

MacSync-Lite e MacSync possono essere installati contemporaneamente. **Non utilizzare entrambi sulle stesse radici sincronizzate.** Le configurazioni, i database, i lock e il sistema di aggiornamento di Lite sono indipendenti.

## Sicurezza e limiti

> MacSync-Lite v0.1.5 è una release pubblicata e validata in laboratorio; resta il collaudo operativo sull'archivio reale. La sincronizzazione speculare non sostituisce un backup indipendente.

Il motore mantiene controlli sulle identità delle cartelle, sulla disponibilità dei volumi, sui conflitti di percorso e sulle cancellazioni massive. Se un'operazione lascia uno stato incerto, il recupero mirato tenta di verificarne l'esito. In caso di divergenza o identità non confermabile, è necessaria una verifica archivio esplicita. Se dopo un arresto anomalo non è possibile dimostrare la terminazione del processo di trasferimento, può essere necessario riavviare il Mac.

La riserva del 15% si basa sulla capacità rilevata durante l'ultima scansione destinazione e aggiornata mediante le operazioni registrate nel database locale. Non vengono effettuate interrogazioni supplementari di capacità durante la sincronizzazione ordinaria. La stima non garantisce il 15% di spazio fisicamente libero se intervengono scritture esterne o variazioni di allocazione. Per prudenza, lo spazio recuperato dalle cancellazioni e le riserve di operazioni incerte non vengono riaccreditati fino alla successiva scansione destinazione.

Gli errori circoscritti vengono isolati e le operazioni indipendenti proseguono. I file presenti solo sul server, non ancora inventariati, saranno rilevati alla successiva scansione destinazione. Le cancellazioni potenzialmente correlate a trasferimenti non completati possono essere rimandate. Le protezioni contro cancellazioni massive sono configurabili. Il pulsante Azzera dati ripristina soltanto i dati interni di Lite, non gli archivi sincronizzati.

Le destinazioni devono essere dedicate alla sincronizzazione: i controlli non garantiscono l'assenza di conflitti con altri programmi che scrivono contemporaneamente sugli stessi percorsi.

La riconnessione automatica SMB richiede che rete, eventuale VPN, server e credenziali autorizzate siano disponibili. Non sostituisce un client VPN. Se una condivisione viene rimontata in una posizione diversa, la sua identità deve essere confermata prima di riutilizzare lo snapshot; le preferenze di mirroring vengono conservate.

I test locali, i test SMB in laboratorio, la compilazione Universal e i test di installazione e rifiuto degli aggiornamenti alterati sono stati completati. L'avvio al login e il rimontaggio automatico con le credenziali dell'utente devono ancora essere collaudati sul Mac effettivo.

## Aggiornamenti

Dopo la prima installazione, utilizza **Impostazioni → Aggiornamenti** per controllare le nuove versioni. MacSync-Lite dispone di un proprio feed Sparkle firmato, separato da quello di MacSync.

Gli aggiornamenti vengono installati previa conferma e dopo il backup della configurazione e del database locale. La v0.1.5 mantiene la chiave pubblica Sparkle e l'identificativo della v0.1.0, consentendo l'aggiornamento dall'applicazione.

---

[Release e download](https://github.com/Peppio1/MacSync-Lite/releases/latest) · [Architettura](docs/ARCHITECTURE.md) · [Segnalazioni e problemi](https://github.com/Peppio1/MacSync-Lite/issues)
