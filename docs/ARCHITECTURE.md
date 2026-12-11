# Architettura MacSync-Lite — v0.1.5 Build 6

## Identità e inventario
- Applicazione indipendente (bundle ID `com.peppio1.macsync-lite`), Application Support/MacSync-Lite, SQLite, impostazioni, lock e feed Sparkle dedicati. Nessun FSEvents o monitoraggio continuo delle modifiche ai file. Mai eseguire MacSync e Lite sulle stesse radici.
- Coppie disgiunte, binding persistente e verifica dell'identità di sorgente/destinazione; esclusione di `.DS_Store` e `._*` dalle scansioni e dai trasferimenti. Scansione sorgenti indipendente; scansione destinazione rinnova snapshot dopo inventario riuscito, prima inizializzazione richiede anche metadati sorgenti. Le scansioni non autorizzano implicitamente una nuova destinazione.
- Snapshot con dimensione, mtime e identità del file; prova sorgente associata, confronto con tolleranza temporale e gestione case/Unicode. Confronto metadati non equivale a verifica crittografica. Modifiche esterne non rilevate su percorsi non interessati fino alla scansione destinazione.
- Capacità rilevata solo durante scansione destinazione, per volume; ledger persistente e simulazione prudente della riserva del 15%. Nessun controllo aggiuntivo della capacità nella sync ordinaria; scritture esterne possono rendere la stima non attuale.

## Trasferimenti e recupero
- Sync: scansione sorgenti, rettifica automatica dei nomi incompatibili con suffissi anti-collisione, confronto snapshot, preflight, creazione directory e copie prima delle eliminazioni su tutte le coppie. Rclone per trasferimenti su tutte le destinazioni, nessun fallback nativo di copia.
- Nuovi file idonei: lotti fino a 32 file / 128 MiB. Rclone con elenco esplicito, protezioni e verifica individuale; aggiornamenti restano singoli. Su locale workspace privato e pubblicazione esclusiva; su SMB Rclone diretto. Pubblicazione locale non è una copia nativa sostitutiva.
- Intenti e journal persistenti prima di mutare; conferme individuali e snapshot/eventi/capacità aggiornati transazionalmente. Recupero mirato dei trasferimenti incerti; proseguire solo con operazioni indipendenti e comprovate. Se esito o identità non dimostrabili, preservare dati e richiedere verifica. Nessuna cancellazione ricorsiva.
- Mirror di default con protezioni contro cancellazioni massive, conflitti, spostamenti incompleti e radici non riconosciute. Verifica assenza sorgente e identità destinazione; nessuna cancellazione su inventario incompleto. Destinazione dedicata, nessuna garanzia contro scritture esterne concorrenti.

## Pianificazione e interfaccia
- Una operazione per istanza. Pianificazioni separate, coordinamento stesso giorno attivo di default: attendere scansione destinazione, poi sync ordinaria con scansione sorgenti, consumando lo slot automatico originale; errore/annullamento blocca il ciclo concatenato. Operazioni manuali distinte.
- UI SwiftUI: Panoramica, Registro attività, Impostazioni; totali sorgente/destinazione, avanzamento, velocità media, log persistenti con dettagli paginati ed export.
- Login e background opzionali, rimontaggio SMB con credenziali macOS e VPN già disponibile; binding verificato prima di riutilizzare snapshot. Annullamento cooperativo; I/O SMB può bloccarsi a livello kernel.
- Sparkle indipendente, aggiornamento confermato dall'utente, backup verificato di stato locale a motore fermo.

[Note v0.1.5](RELEASE_v0.1.5.md) · [Workflow](WORKFLOWS.md) · [Aggiornamenti](UPDATES.md). Collaudo operativo ancora necessario.
