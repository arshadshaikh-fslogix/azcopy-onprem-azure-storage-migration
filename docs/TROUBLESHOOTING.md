# Troubleshooting

Job logs and plans are in the `azcopy-logs` folder. A 403 does not improve with retries, so fix permissions first.

| Symptom | Likely cause | Fix |
|---|---|---|
| `403 AuthorizationPermissionMismatch` on every file | The identity that signed the user delegation SAS has no data role | Assign Storage Blob Data Contributor (upload) or Reader (download), wait 5 to 10 min, generate a new SAS |
| `403 AuthenticationFailed`, `Signature not valid`, expired | SAS expired, not yet valid, or URL copied incompletely | Generate a new SAS and paste the full URL including everything after `?`. The scripts print the expiry and refuse an expired token |
| `403 AuthorizationFailure` on all requests | Storage account firewall does not allow the source IP, or the SAS IP lock does not match the machine's public IP | Add the machine's public IP to the account's networking and to `-AllowedIp` |
| `List` errors on download | SAS without List permission | Create the download SAS with `r l` |
| Container not found / invalid name | Underscore in the container name | Use `profiles-backup` (lowercase letters, digits, hyphens) |
| Timeout or `no such host` | Outbound 443 blocked, DNS or proxy | `Test-NetConnection <account>.blob.core.windows.net -Port 443`; set `HTTPS_PROXY` if needed |
| Very slow or broken transfers | SSL/TLS inspection on the firewall | Request a bypass for `*.blob.core.windows.net` |
| `running scripts is disabled` or `not digitally signed` | PowerShell execution policy or blocked download | `powershell -ExecutionPolicy Bypass -File ...` or right-click the `.ps1` > Properties > Unblock |
| `azcopy.exe not found` | AzCopy is not next to the scripts | Copy `azcopy.exe` into the script folder, add it to PATH, or use `-AzCopyPath` |
| Download check says `MISMATCH` | Destination folder was not empty, or some files failed | Use an empty folder, check the failed-files section of the report, re-run |
| Upload stops mid-way with 403 after hours | SAS expired during the transfer | Issue a new SAS with a longer `-ValidHours` and run the same command again; finished files are skipped |
| Disk full on download | Not enough free space | Free space (data + 10 percent) and re-run; finished files are skipped |
| Internet slow for other users | AzCopy uses all available bandwidth | Use `-CapMbps` (60 to 70 percent of the link), lower `-Concurrency`, or run at night |
| A profile was uploaded while in use, copy looks inconsistent | VHD/VHDX attached to a live session was read mid-write | Re-upload that profile to a new container/prefix during a sign-out window; `--overwrite=false` will not refresh it |
