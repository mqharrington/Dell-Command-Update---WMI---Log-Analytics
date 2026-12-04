.FILES

 dcuhistory.ps1 - this script will read the local WMI for DCU update history.  Write that data to the local registry then upload it to your Log Analytics workbook in Azure.

 DCUWMIDATA.workbook - this is a .json file that you can import into your workbook.  NOTE:  you will have to modify to match your environment.

 DCUWMI.json - When you create your workbook it will want a .json file.  You can use this one.  This is based on what is written to the local registry.

 QueryWMIDCU.ps1 - script to read Dell Command Update data in WMI. 


.OTHER RESOURCES
GitHub - skipbraun/Dell-Command-Update-Scripts: Sample scripts for various types of DCU management and reporting. · GitHub
[Dell Command | Update Reporting Options](https://www.youtube.com/watch?v=i7a9JzWk33o)
