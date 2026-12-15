# MacSync-Lite v0.1.6 — Build 7

Aggiornamento correttivo per macOS 13 Ventura e successivi, Universal (Intel e Apple Silicon).

## Prestazioni
- Trasferimenti Rclone a lotti: conferme raggruppate in una sola transazione SQLite per lotto normale, senza rinunciare alle verifiche byte per byte.
- Indice temporaneo delle cartelle antenate su APFS: riduce le enumerazioni ripetute durante le copie, mantenendo i controlli di identità e invalidazione a ogni variazione.
- Registro con tempi separati di preparazione, trasferimento, journal e verifica/pubblicazione.

## Recupero e azzeramento
- L'azzeramento dei dati è consentito quando tutti i worker risultano sicuramente terminati, anche dopo un trasferimento interrotto. Rimuove lo stato privato dell'applicazione, non gli archivi sorgente o destinazione.
- Una scansione destinazione manuale può ricostruire lo snapshot dopo un lotto interrotto e fermo. Nessuna eliminazione di file temporanei non verificati; i worker non accertati continuano a bloccare le operazioni rischiose.
- Le scansioni automatiche non scartano journal incerti.
- Migliorato il caricamento all'avvio di configurazione e dati cumulativi, il riconoscimento delle cartelle e la diagnostica in caso di avvio non completato.

## Pianificazione
- Le scadenze saltate durante lo spegnimento o la chiusura dell'applicazione non vengono recuperate all'avvio.
- Rimangono invariati giorni, orari e cadenza delle scansioni. Quando scansione destinazione e sincronizzazione sono previste nello stesso giorno, la sincronizzazione segue la scansione riuscita, senza duplicare lo slot originario.
- Le catene scadute o interrotte non vengono rilanciate automaticamente all'avvio. Le prenotazioni ancora future rimangono valide.

## Compatibilità e collaudi
- Migrazioni verificate dalle versioni 0.1.3, 0.1.4 e 0.1.5, compresi journal e archivi preservati dopo l'interruzione.
- Test locali, SMB reale in laboratorio, rimontaggio, interfaccia nativa, pacchetto Universal e verifiche Sparkle superati nella validazione candidata [49669757684](https://github.com/Peppio1/MacSync-Lite/actions/runs/49669757684) e [UI 49607972891](https://github.com/Peppio1/MacSync-Lite/actions/runs/49607972891).
- Benchmark sintetico su 100 file, 555.745.280 byte: circa 6,9–9,9 volte più rapido in locale e 1,9–2,5 volte su SMB loopback rispetto ai trasferimenti individuali nelle ultime prove. Non è un confronto diretto fra v0.1.5 e v0.1.6, né una misura sulla VPN o sugli archivi dell'utente.
- L'applicazione è firmata ad hoc, non notarizzata; gli aggiornamenti Sparkle hanno firma indipendente. Le verifiche di laboratorio non sostituiscono il collaudo operativo.

## Installazione
Usare l'aggiornamento integrato o il DMG Universal della release ufficiale. Conservare configurazione e database esistenti: non eliminare manualmente il journal. Prima di attivare il mirroring automatico su archivi di produzione, verificare una sincronizzazione controllata e la correttezza dei percorsi.
