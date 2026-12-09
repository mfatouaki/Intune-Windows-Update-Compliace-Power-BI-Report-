<img width="960" alt="image" src="https://github.com/user-attachments/assets/b6270333-a381-45da-8675-d4fb5d6ddcd4" />

# Intune - Windows Update compliance report (v2)

Pipeline : `Intune-ExportInventory.ps1` -> `WU_ComplianceReport.ps1` -> `Windows Update compliance report.pbit`

## 1. Export Intune (Graph)
```powershell
# Une seule fois, avec le compte qui lancera la tache planifiee (UserName = client id, Password = secret)
Get-Credential | Export-Clixml D:\Secrets\intune-graph.xml

.\Intune-ExportInventory.ps1 -TenantId <tenant-id> -CredentialFile D:\Secrets\intune-graph.xml `
    -OutputCsv D:\Intune\Devices\IntuneDevices.csv
```
Permission Graph (application) : `DeviceManagementManagedDevices.Read.All`.

## 2. Calcul de conformite
```powershell
.\WU_ComplianceReport.ps1 -DeviceCsv D:\Intune\Devices\IntuneDevices.csv -OutputFolder D:\Intune\Report -GraceDays 7
```
Produit `IntuneUpdatesReport.csv` (1 ligne / appareil), `ComplianceHistory.csv` (1 ligne / execution, pour la tendance)
et `PatchList.cache.csv` (secours si Microsoft est injoignable, ou `-Offline`).

| Statut | Regle |
|---|---|
| Compliant | build >= derniere MAJ de securite requise pour sa branche (publiee depuis >= `GraceDays` jours) |
| Non-Compliant | build inferieur, ou branche plus servie (derniere MAJ > `ServicingCutoffDays` jours) |
| Unknown | build absent / non reconnu (Insider, OS non renseigne...) |

## 3. Power BI
Ouvrir le `.pbit`, renseigner les deux parametres `ReportPath` et `HistoryPath` (chemins des deux CSV), Charger.
Page **Overview** : KPI, statut, conformite par version, tendance, modeles non conformes, KB a deployer.
Page **Devices** : 5 filtres + tableau detaille trie par nombre de MAJ manquantes.

`Build-Pbit.ps1` regenere le `.pbit` a partir de l'original (modele + pages).
