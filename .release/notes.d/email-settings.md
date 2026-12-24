## See and test a server's email from Desktop

A super admin now has an **Email** section on each server. It shows how the server sends alerts, weekly recaps and security
notices, who gets them, and what was sent recently.

- **Send Test Email** shows whether the email went out. If it didn't, you see the provider's own reason and what to do,
  such as verifying the sender's address or getting an Amazon SES account out of the sandbox.
- Servers up to 1.42 take changes to these settings in their web console only. Desktop says so and opens the page there.
- On a server that allows changes from a Mac, you can set up Amazon SES here with the same one-click setup in AWS as a
  storage credential, or use Resend with an API key, and choose who gets what.
