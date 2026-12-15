# MacSync-Lite v0.1.6 — Build 7 (candidata, non pubblicabile)

Prima fase correttiva dopo il collaudo operativo v0.1.5 del 15 dicembre 2026.
- Azzeramento consentito dopo prova della terminazione di tutti i worker; nessuna modifica alle radici sincronizzate.
- Scansione destinazione esplicita dopo lotto fermo: sostituzione atomica dello snapshot e del journal della coppia; nessuna pubblicazione temporanei, nessuna prova sorgente assegnata ai membri incerti.
- Interfaccia: reset accessibile anche se l'inizializzazione fallisce, errore esplicito, niente sovrascrittura della diagnostica con messaggi di configurazione. Caricamento iniziale senza salvare prematuramente i riepiloghi.
- Conferme normali raggruppate in un'unica transazione FULL per lotto, recupero interrotto ancora incrementale. Verifiche byte per byte e controlli di sicurezza preservati. Nuova fase e misure dei tempi di journal, trasferimento e verifica nel registro tecnico.
- Validazione e benchmark rappresentativi ancora necessari; non pubblicare.
- Le scansioni automatiche non scartano un lotto incerto: resta necessaria una scansione manuale esplicita o ripresa. Diagnostica esportabile dei tempi di preflight, Rclone, journal e verifica/pubblicazione. Benchmark sintetico da 100 file di dimensioni JPG/DNG/PSD, locale/SMB, con scala 500/1000 selezionabile.

- Analisi aggiuntiva del collaudo: la lentezza si concentra su una coppia con numerose cartelle, non sui file più grandi. Indice degli alias degli antenati APFS limitato alla fase copie: riuso solo con identità e timestamp completi del contenitore confermati da descriptor e percorso; controllo live del leaf, invalidazione a ogni variazione; nessun uso su SMB o nelle eliminazioni. Test dedicato con 2.500 cartelle e 100 accessi, collisione e sostituzione; contatori diagnostici esportabili. Validazione necessaria.

## Validazione 10f6b2d8 (15 dicembre)
Run 49600118742: local 47 effettivi/26 skip, SMB 43/43, upgrade 013/014, remount e package success; artifact 16910186799. 100 file / 555.745.280 byte: locale 31,324 s individuale / 4,053 s batch (7,73×); SMB loopback 62,751 / 29,068 s (2,16×). Indice APFS 2.500 cartelle/100 accessi: 2,011 s / 0,044 s, una lettura, 99 riusi. Misure laboratorio, non confronto diretto con v0.1.5.
Aggiunti collaudi mirati di migrazione da v0.1.5 esatta con lotto persistente e avvio nativo del Model con impostazioni/riepiloghi e reset pianificato. Nuovo head ancora da validare; nessuna modifica al motore in questo passaggio.

## Pianificazione: nessun recupero automatico dopo spegnimento
Le scadenze trascorse prima dell'avvio vengono saltate, non rese immediatamente eseguibili. Scansione: conserva intervallo di calendario dall'ultima scansione nota, selezionando la prossima scadenza futura. Sync: giorni/orari scelti, rispettando slot già consumati. Le catene persistenti scadute o interrotte sono bloccate e il solo slot originale viene consumato; le prenotazioni con scansione futura restano valide, inclusa la regola di coordinamento nello stesso giorno. Attesa connessione in sessione continua e completamento oltre mezzanotte invariati. Nuovi test unitari e avvio nativo. Nessuna pubblicazione prima del collaudo.

## Collo di bottiglia della CI
49607986300 tentativi 1 e 2: locale superato, SMB cancellato prima dell'esecuzione (nessuno step o log disponibile), package saltato. Causa infrastrutturale esatta non confermata. Spostato SMB su runner macOS 15 Intel già utilizzato per i test locali; gli upgrade 0.1.3/4/5, che utilizzano solo volumi locali, sono ora un job autonomo. Il package richiede tutti e tre i job (local, upgrade, smb); i collaudi SMB reali e i benchmark fotografici restano obbligatori. Nessuna modifica alle sorgenti del motore o UI. Nuovo workflow da validare.

## Esito della separazione dei collaudi
Run 49663684443: local success; upgrade success per 0.1.3, 0.1.4 e 0.1.5 esatte, marker seed/verify con lotto interrotto, worker incerto bloccato e archivi preservati. SMB Intel fallito nella preparazione Homebrew (timeout 8 min durante bootstrap CMake 4.5.1; nessun test SMB eseguito). Run 49600118742 prova che Samba 4.25.2 arm64_sequoia era installata come bottle su macos-15-arm64. Ripristinato il runner ARM soltanto per SMB, verifica preventiva bottle, limite installazione 15 min, job 55 min. Mantenuti upgrade indipendenti e package vincolato a tutti i gate; sorgenti/test immutati. Nuova CI da verificare.
