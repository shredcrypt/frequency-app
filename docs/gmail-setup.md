# Connecting your Gmail accounts to Frequency

One-time setup, about 10 minutes. Afterwards each extra Gmail account takes about 20 seconds.

**Why you do this yourself:** Frequency is yours alone, so it uses *your own* free Google Cloud
project. Mail travels straight from Google to your Mac. No company sits in the middle (unlike
Beeper's cloud). Frequency never sees your Google password: you sign in on Google's own page.

---

## 1. Create the project
1. Go to <https://console.cloud.google.com> and sign in with the Gmail account you want to own the
   project. Remember which account you picked.
2. Top bar → project picker → **New project**. Name it `Frequency Mail`, then **Create**.
3. Copy the **Project ID** shown on the dashboard (for example `frequency-mail-123456`).

## 2. Turn on two APIs
In **APIs & Services → Library**, search for each of these and click **Enable**:
- **Gmail API**
- **Cloud Pub/Sub API**. This is what makes new mail arrive in about 1–3 seconds.

## 3. Set up the sign-in screen
Open **Google Auth Platform** (left menu; on older consoles it's "OAuth consent screen") → **Get started**:
- App name: `Frequency`. Support email: your address.
- Audience: **External**.
- Contact email: your address → **Create**.

Then:
- **Audience → Publish app → Confirm** (status becomes *In production*).
  ⚠️ Don't skip this. In *Testing* mode Google logs you out every 7 days.
- **Data Access → Add or remove scopes**, tick:
  - `.../auth/gmail.modify` (read, label, archive and send)
  - `.../auth/pubsub` (instant push)

  Then **Update → Save**.

## 4. Create the Mac client
**Clients → Create client**:
- Application type: **Desktop app**. Name: `Frequency Mac`. Click **Create**.
- Copy the **Client ID** (ends in `.apps.googleusercontent.com`) and the **Client secret**.

## 5. Put them in Frequency
Frequency → **Settings (⌘,) → Mail → Google setup**: paste the Client ID, the Client secret and the
Project ID, then click **Save**.

## 6. Add your accounts
**Settings → Mail → Add Gmail account…**
- **First, the account that owns the project**: tick *"This account owns my Google Cloud project"*.
  That account sets up instant push for all your accounts.
- Your browser opens Google. Sign in and choose the account.
- You'll see **"Google hasn't verified this app."** That's expected: the app is yours and
  unpublished. Click **Advanced → Go to Frequency (unsafe)**, then **Continue**.
- Back in Frequency the account appears and imports the last 30 days.
- Repeat for your other accounts. Leave the owner box unticked for those, and tick *Work account* where it applies.

Settings → Mail shows **Instant push (Pub/Sub): On** when it works. If push is off, mail still
syncs every 20 seconds.

---

## Your company domain (later)
- **Google Workspace**: add it exactly like a Gmail account (step 6). If the company admin restricts
  third-party apps, ask them to allow your OAuth client ID.
- **Anything else** (Microsoft 365, Zoho, Fastmail, iCloud…): **Settings → Mail → Add other email
  (IMAP)**. Frequency fills in the common servers. Most providers want an **app password**,
  which you create in the provider's security settings.

## Removing access
Settings → Mail → **Remove** deletes that account's mail from this Mac only. To also revoke
Frequency's access on Google's side: <https://myaccount.google.com/permissions>.
