## AWS without access keys

An AWS credential can now sign in with IAM Roles Anywhere: the server uses a certificate and temporary credentials, so no
long-lived access key is created or stored. In **Credentials**, add an AWS credential and choose **Set Up in AWS**. The
AWS console opens in your browser with everything filled in, and AWS can create the bucket too. Create the stack, then
paste the setup code it shows.

An existing AWS access key converts in place: open it with **Edit…** and do the same. Its vaults keep using it. This needs
a server that supports it; for older servers, the sheet asks for an access key as before.
