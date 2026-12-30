# Security

SwopWay listens on loopback and stores local credentials protected by Windows DPAPI. Protected files remain sensitive and must not be shared; do not publish `secrets.dpapi`, `secure.json`, `auth.json`, `config.thin.yaml`, API keys, Claude desktop entry backups under `%LOCALAPPDATA%\SwopWay\backups\claude-3p`, legacy backups under `%LOCALAPPDATA%\LiteGateway`, or diagnostic material containing secrets.

Please report suspected vulnerabilities privately through GitHub's private vulnerability reporting feature for this repository. Do not post exploit details or credentials in public issues. Include reproduction steps and a redacted diagnostic report when appropriate.

Windows account access, endpoint ownership verification, and upstream provider security remain important parts of the threat boundary.
