# Domain Join

## join_DomainByOU.ps1

BigFix runs Select first, then Join. Select has to run as the logged on user so the menu shows up on screen. A BigFix action running as SYSTEM has no visible window. Join needs SYSTEM for the admin rights to rename and join. The script is BigFix only: running it with neither switch fails with exit code `1`.

```
powershell.exe -ExecutionPolicy Bypass -File "<PATH>\join_DomainByOU.ps1" -CsvPath "<CSV PATH>" -DomainName "<DOMAIN>" -SelectOnly
powershell.exe -ExecutionPolicy Bypass -File "<PATH>\join_DomainByOU.ps1" -CsvPath "<CSV PATH>" -DomainName "<DOMAIN>" -JoinUser "<SERVICE ACCOUNT>" -JoinPassword "<PASSWORD>"
```

Logs:
- Select: `C:\ProgramData\DomainJoin\join_DomainByOU_Select_<timestamp>.log`
- Join: `C:\Windows\Temp\join_DomainByOU_Join_<timestamp>.log`

The Join log has the password in it while the script runs, and the script blanks it out when it finishes. It goes in `C:\Windows\Temp` because normal users can read files in ProgramData but can't open files SYSTEM creates in `C:\Windows\Temp`. The BigFix team should still check whether BigFix logs the command lines it runs.

### OU list CSV
Kept on the root of C: (for example `C:\OUList.csv`) and passed in with `-CsvPath`. Needs these headers (see `OUList_Example.csv`, the OUs in it are placeholders):

| Header | What it is |
|--------|------------|
| Name   | What the tech sees in the menu |
| Prefix | Start of the computer name |
| OUPath | Distinguished name of the OU. It has commas, so wrap it in quotes |

