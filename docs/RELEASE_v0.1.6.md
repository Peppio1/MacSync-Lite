# MacSync-Lite v0.1.6 — Build 7 (candidata, non pubblicabile)

Prima fase correttiva dopo il collaudo operativo v0.1.5 del 15 dicembre 2026.
- Azzeramento consentito dopo prova della terminazione di tutti i worker; nessuna modifica alle radici sincronizzate.
- Scansione destinazione esplicita dopo lotto fermo: sostituzione atomica dello snapshot e del journal della coppia; nessuna pubblicazione temporanei, nessuna prova sorgente assegnata ai membri incerti.
- Interfaccia: reset accessibile anche se l'inizializzazione fallisce, errore esplicito, niente sovrascrittura della diagnostica con messaggi di configurazione. Caricamento iniziale senza salvare prematuramente i riepiloghi.
- Conferme normali raggruppate in un'unica transazione FULL per lotto, recupero interrotto ancora incrementale. Verifiche byte per byte e controlli di sicurezza preservati. Nuova fase e misure dei tempi di journal, trasferimento e verifica nel registro tecnico.
- Validazione e benchmark rappresentativi ancora necessari; non pubblicare.
- Le scansioni automatiche non scartano un lotto incerto: resta necessaria una scansione manuale esplicita o ripresa. Diagnostica esportabile dei tempi di preflight, Rclone, journal e verifica/pubblicazione. Benchmark sintetico da 100 file di dimensioni JPG/DNG/PSD, locale/SMB, con scala 500/1000 selezionabile.

- Analisi aggiuntiva del collaudo: la lentezza si concentra su una coppia con numerose cartelle, non sui file più grandi. Indice degli alias degli antenati APFS limitato alla fase copie: riuso solo con identità e timestamp completi del contenitore confermati da descriptor e percorso; controllo live del leaf, invalidazione a ogni variazione; nessun uso su SMB o nelle eliminazioni. Test dedicato con 2.500 cartelle e 100 accessi, collisione e sostituzione; contatori diagnostici esportabili. Validazione necessaria.
