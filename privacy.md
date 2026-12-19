# Privacy policy: rclone (personal Google Drive client)

This OAuth client is used by one person, the repository owner, to run [rclone](https://rclone.org/) on their own computer against their own Google Drive. It backs up their files with the scripts in [this repository](https://github.com/BurnyCoder/rclone-d-backup).

- **Data accessed:** the owner's own Google Drive files and metadata, through the Google Drive API scopes `drive`, `docs` and `drive.metadata.readonly`.
- **Where it goes:** only between the owner's computer and the owner's Google Drive. rclone talks to Google directly. No server operated by this project receives, stores or sees any data.
- **Sharing:** none. No data is sold, shared, or used for advertising or analytics.
- **Storage of credentials:** the OAuth token is stored only in the local rclone config file on the owner's computer.
- **Revoking access:** at <https://myaccount.google.com/permissions>.

Contact: open an issue at <https://github.com/BurnyCoder/rclone-d-backup/issues>.
