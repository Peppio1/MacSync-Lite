# MacSync-Lite v0.1.7 — Build 8

Aggiornamento correttivo Universal per macOS 13 e successivi.

- Recupero prudente dei journal interrotti e scansioni correttive per snapshot incerti, anche in modalità automatica quando i worker sono sicuramente terminati.
- Migliore riconciliazione delle cancellazioni speculari e isolamento degli errori indipendenti, mantenendo le protezioni di identità, spazio e cancellazione massiva.
- Diagnostica delle cause quando accertabili, contatori di recupero e cancellazioni sospese, esportazione CSV dettagliata.
- Conservazione della configurazione, del database, delle pianificazioni e della compatibilità Sparkle.

La validazione della candidata precedente ha superato i test locali, l'upgrade dalla v0.1.6, SMB di laboratorio e Sparkle ([run 97](https://github.com/Peppio1/MacSync-Lite/actions/runs/49928247962)). La pubblicazione richiede la validazione completa del codice finale su main. Il collaudo sulla VPN e sul server reale resta necessario.

Aggiornare tramite Impostazioni → Aggiornamenti. Conservare il database e verificare una scansione destinazione e una sincronizzazione controllata prima del funzionamento non presidiato.
