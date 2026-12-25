# Connecting Fanvue

Frequency uses your own Fanvue app, so nobody else's server sees your account.

1. Open <https://www.fanvue.com/dev> with your creator account, click **Create app** and give it a name. Copy the Client ID
   and the Client Secret right away: Fanvue shows the secret only once.
2. On **App details**, choose the type **API only**. Then, on the **Authentication** tab:
   - add this exact redirect address: `http://localhost:3000/api/oauth/callback`
   - tick these permissions (Fanvue calls them scopes): `read:self`, `read:media`, `write:media`, `write:post`,
     `read:chat`, `write:chat`, `read:insights`, `read:fan`
   - save
3. Make a text file called `fanvue.env` in `~/Library/Application Support/Frequency/` with these lines:

   ```
   OAUTH_CLIENT_ID=your client id
   OAUTH_CLIENT_SECRET=your client secret
   ```

   Optional, for automatic captions: `MISTRAL_API_KEY=your key`
4. In Frequency, sign in to Fanvue in Settings → Accounts.
5. When it says you are signed in, delete `fanvue.env`. Frequency has copied it into its encrypted library.

If the sign-in fails:

- Something else on the Mac may be using port 3000 (often a web project). Close it and try again.
- Wrong ID or secret, or you made a new secret: correct `fanvue.env` (make it again if you deleted it) and sign in again. As
  long as the file is there, Frequency uses it instead of what it saved.
- If Fanvue says a permission or scope is missing, tick it in step 2, save, and sign in again.
