#if DEBUG
import Foundation
import Synchronization
import VHContract
import VHTransport

/// PREVIEW DATA, DEBUG only: a new server's setup guide, for `#Preview`s and `DebugSnapshot`. The text is what a server
/// answered (vaulthalla-server's web/tests/e2e/fixtures/setupGuide.json). `-VHDebugSetupGuide <question id>|summary`
/// opens it there; `-VHDebugSetupGuideAnswered YES` answers everything but the keys first.
nonisolated enum SetupGuidePreviewData: PreviewFeature {
    private static let state = Mutex(initial())

    static func answer(_ command: WsCommand, _ payload: some Sendable, from transport: PreviewTransport)
        throws(WsError) -> Any?
    {
        guard command.rawValue.hasPrefix("setup.guide.") else { return nil }
        guard transport.scenario == .full else { throw .denied("Only super admins may do that.") }
        switch command {
        case .setupGuideState:
            return state.withLock { Ws.Setup.Guide.State.Response(status: $0.status, question: $0.question) }
        case .setupGuideGet:
            return Ws.Setup.Guide.Get.Response(guide: state.withLock { $0 })
        case .setupGuideUpdate:
            guard let update = payload as? Ws.Setup.Guide.Update.Payload else { throw .invalid("Bad payload.") }
            return state.withLock {
                $0.status = update.status.rawValue
                return Ws.Setup.Guide.Update.Response(status: $0.status, question: $0.question)
            }
        case .setupGuideAnswer:
            guard let answer = payload as? Ws.Setup.Guide.Answer.Payload else { throw .invalid("Bad payload.") }
            return Ws.Setup.Guide.Answer.Response(guide: state.withLock {
                set(&$0, question: answer.question, choice: answer.choice)
                return $0
            })
        case .setupGuideRecommended:
            return Ws.Setup.Guide.Recommended.Response(guide: state.withLock {
                useRecommended(&$0)
                return $0
            })
        default: return nil
        }
    }

    private static func initial() -> WsModel.SetupGuide {
        guard var guide = try? JSONDecoder().decode(WsModel.SetupGuide.self, from: Data(json.utf8)) else {
            preconditionFailure("The setup guide's PREVIEW DATA doesn't decode")
        }
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "VHDebugSetupGuide") != nil { guide.status = WsModel.SetupGuide.Status.new }
        if defaults.bool(forKey: "VHDebugSetupGuideAnswered") { useRecommended(&guide) }
        return guide
    }

    private static func useRecommended(_ guide: inout WsModel.SetupGuide) {
        for question in guide.steps.flatMap(\.questions) where !question.answered && question.id != "keys" {
            set(&guide, question: question.id, choice: question.preselected.isEmpty ? question.recommended : question.preselected)
        }
    }

    private static func set(_ guide: inout WsModel.SetupGuide, question id: String, choice: String) {
        for step in guide.steps.indices {
            for index in guide.steps[step].questions.indices where guide.steps[step].questions[index].id == id {
                let title = guide.steps[step].questions[index].choices.first { $0.id == choice }?.title
                guide.steps[step].questions[index].current = choice
                guide.steps[step].questions[index].answer = title ?? choice
                guide.steps[step].questions[index].answered = true
            }
        }
        guide.answered = Int64(guide.steps.flatMap(\.questions).count { $0.answered })
    }

    private static let json = #"""
    {
     "answered": 0,
     "facts": [
      {"keys": ["lockbox.enabled"], "text": "Lockboxes let people here ask somebody for a password through a one-time link. An answer nobody has opened is lost when the server restarts."},
      {"keys": ["s3_gateway.enabled"], "text": "Other programs can use your vaults like an S3 bucket. That is off."},
      {"keys": ["mount.mode"], "text": "On a Linux server, vaults also appear as folders under /mnt/vaulthalla."},
      {"keys": ["transfer.max_file_bytes"], "text": "One file can be 68.7 GB at most."},
      {"keys": ["transfer.session_idle_ttl_hours"], "text": "An interrupted upload can go on for 24 hours."},
      {"keys": ["transfer.http.max_part_bytes"], "text": "Behind Cloudflare, uploads travel in pieces of 67.1 MB. Keep them under 95 MB there."},
      {"keys": ["preview.media.transcode"], "text": "Videos, camera RAW and CAD files need extra packages for previews."},
      {"keys": ["logging.file_paths"], "text": "Logs name files by number, not by name. Only in config.yaml, needs a restart."},
      {"keys": ["cloud.endpoint"], "text": "Vaulthalla Cloud isn’t contacted unless you link this server or choose its price list."}
     ],
     "open": [
      {"id": "keys", "text": "If this machine breaks, nobody can open the files again.", "title": "Your keys aren’t backed up"},
      {"id": "backup", "text": "Copy the database, the server’s folder and the keys to another place.", "title": "No backup that the server knows of"},
      {"id": "email", "text": "Without it, the server can’t send warnings, and links for named people don’t work.", "title": "Email isn’t set up"}
     ],
     "question": null,
     "status": "started",
     "steps": [
      {
       "facts": [
        {"keys": ["trash.max_size", "trash.low_space"], "text": "How much of the disk the trash may take is under Settings. A vault can have a time of its own."}
       ],
       "id": "deleted",
       "questions": [
        {
         "answer": "One day",
         "answered": false,
         "applies": "Works at once, also for what is in the trash already",
         "choices": [
          {"id": "hours_2", "text": "For a quick undo. Takes up the least room.", "title": "2 hours", "unavailable": ""},
          {"id": "day", "text": "Enough to notice most mistakes.", "title": "One day", "unavailable": ""},
          {"id": "week", "text": "For mistakes you notice late.", "title": "One week", "unavailable": ""},
          {"id": "off", "text": "Nobody can bring them back, not even you.", "title": "Don’t keep them", "unavailable": ""}
         ],
         "current": "day",
         "id": "trash",
         "keep_in_mind": "When the trash is full or the disk runs low, the oldest files go first, even before their time is up. If a vault’s sync can replace files, it keeps them for at least an hour.",
         "keys": ["trash.keep"],
         "name": "Deleted files",
         "preselected": "day",
         "recommended": "day",
         "text": "When someone deletes or replaces a file, the old one waits in the trash first. Until it’s gone from there, you can bring it back.",
         "title": "How long should deleted files be kept?",
         "value": null
        },
        {
         "answer": "One day",
         "answered": false,
         "applies": "Counts for vaults deleted from now on",
         "choices": [
          {"id": "minutes", "text": "Enough for a wrong click.", "title": "5 minutes", "unavailable": ""},
          {"id": "day", "text": "Enough to notice that something is missing.", "title": "One day", "unavailable": ""},
          {"id": "week", "text": "The files take up room that long.", "title": "One week", "unavailable": ""}
         ],
         "current": "day",
         "id": "deleted_vaults",
         "keep_in_mind": "When the time is up, all files of that vault are gone for good. “Delete now” doesn’t wait at all.",
         "keys": ["vaults.retention_window"],
         "name": "Deleted vaults",
         "preselected": "day",
         "recommended": "day",
         "text": "Deleting a vault takes away all its files at once. For a while, you can still restore it.",
         "title": "How long can a deleted vault be brought back?",
         "value": null
        }
       ],
       "title": "When something is deleted"
      },
      {
       "facts": [
        {"keys": ["auth.mfa.recovery_cooldown_hours"], "text": "After a sign-in with a recovery code, sensitive changes wait 24 hours."},
        {"keys": ["auth.identity_check.all_vaults"], "text": "Any vault can ask again who you are before it opens."}
       ],
       "id": "access",
       "questions": [
        {
         "answer": "Administrators",
         "answered": false,
         "applies": "Works at once",
         "choices": [
          {"id": "admins", "text": "Others can turn it on for themselves.", "title": "Administrators", "unavailable": ""},
          {"id": "all", "text": "They set it up at their next sign-in.", "title": "Everyone", "unavailable": ""},
          {"id": "optional", "text": "A stolen password is then enough to get in.", "title": "Nobody has to", "unavailable": ""}
         ],
         "current": "admins",
         "id": "second_step",
         "keep_in_mind": "Everyone else is protected by a password alone until they turn it on for themselves.",
         "keys": ["auth.mfa.policy"],
         "name": "Second step at sign-in",
         "preselected": "admins",
         "recommended": "admins",
         "text": "After the password, the server also asks for a passkey or a code from an app.",
         "title": "Who needs a second step to sign in?",
         "value": null
        },
        {
         "answer": "Not available",
         "answered": false,
         "applies": "Works at once",
         "choices": [
          {"id": "yes", "text": "Everyone adds their own under Account.", "title": "Yes, at files.example.com", "unavailable": ""},
          {"id": "no", "text": "Passwords and codes from an app still work.", "title": "Not now", "unavailable": ""}
         ],
         "current": "no",
         "id": "passkeys",
         "keep_in_mind": "If that name changes later, every passkey stops working and has to be set up again. With an address made of numbers, passkeys never work.",
         "keys": ["auth.webauthn.rp_id", "auth.webauthn.origins"],
         "name": "Passkeys",
         "preselected": "yes",
         "recommended": "yes",
         "text": "That’s called a passkey. It belongs to the name you open the console with, here files.example.com.",
         "title": "Let people sign in with Touch ID or a security key?",
         "value": null
        },
        {
         "answer": "30 minutes",
         "answered": false,
         "applies": "Works at once",
         "choices": [
          {"id": "minutes_15", "text": "For computers several people use.", "title": "15 minutes", "unavailable": ""},
          {"id": "minutes_30", "text": "Fine for most.", "title": "30 minutes", "unavailable": ""},
          {"id": "hours_2", "text": "For a computer only you use.", "title": "2 hours", "unavailable": ""},
          {"id": "never", "text": "They still sign in again after 7 days.", "title": "Never", "unavailable": ""}
         ],
         "current": "minutes_30",
         "id": "idle",
         "keep_in_mind": "An open page that nobody uses counts as idle. Vaulthalla Desktop stays connected.",
         "keys": ["services.connection_lifecycle_manager.idle_timeout_minutes"],
         "name": "Sign out when idle",
         "preselected": "minutes_30",
         "recommended": "minutes_30",
         "text": "After this long without a click or a key, they have to sign in again.",
         "title": "When should the console sign people out?",
         "value": null
        },
        {
         "answer": "Only from this computer",
         "answered": false,
         "applies": "Works at once, after you confirm it’s you",
         "choices": [
          {"id": "no", "text": "Right if the app runs on the server itself.", "title": "Only from this computer", "unavailable": ""},
          {"id": "yes", "text": "You approve each one. They must reach port 36972.", "title": "From other computers too", "unavailable": ""}
         ],
         "current": "no",
         "id": "desktop",
         "keep_in_mind": "While this is off, the app can’t connect from another Mac, even if the console opens there.",
         "keys": ["device_server.remote"],
         "name": "Vaulthalla Desktop",
         "preselected": "no",
         "recommended": "no",
         "text": "Vaulthalla Desktop is the Mac app. It has its own way in, separate from this console.",
         "title": "May Vaulthalla Desktop connect from other computers?",
         "value": null
        },
        {
         "answer": "Anyone with the link",
         "answered": false,
         "applies": "Works at once, also for links already sent",
         "choices": [
          {"id": "anyone", "text": "Easy to send, easy to pass on.", "title": "Anyone with the link", "unavailable": ""},
          {"id": "named", "text": "They confirm their email address first. Needs email.", "title": "Only people you name", "unavailable": ""},
          {"id": "nobody", "text": "Links already sent stop working too.", "title": "No links", "unavailable": ""}
         ],
         "current": "anyone",
         "id": "links",
         "keep_in_mind": "A link can be passed on. A share link without an end date works until you take it back.",
         "keys": ["sharing.enabled", "sharing.enable_anonymous", "sharing.enable_email_validated"],
         "name": "Links and gifts",
         "preselected": "anyone",
         "recommended": "anyone",
         "text": "People can send files and gifts as a link, also to somebody without an account.",
         "title": "Who may open links you send?",
         "value": null
        }
       ],
       "title": "Who can get in"
      },
      {
       "facts": [
        {"keys": ["stats_snapshots.retention_days", "stats_snapshots.rollup_1h_retention_days"], "text": "Statistics are kept for up to a year."},
        {"keys": ["auditing.audit_log.max_retained_logs_size"], "text": "Log files take 1 GB at most."},
        {"keys": ["disk.keep_free"], "text": "The server always keeps some of its disk free. When there is less, it takes no new files."}
       ],
       "id": "space",
       "questions": [
        {
         "answer": "Not chosen",
         "answered": false,
         "applies": "Works at once",
         "choices": [
          {"id": "self", "text": "Once a day, from the providers you use.", "title": "It looks them up itself", "unavailable": ""},
          {"id": "cloud", "text": "Uses our list too when its own is out of date.", "title": "Vaulthalla Cloud as a backup", "unavailable": ""},
          {"id": "later", "text": "No estimates until then.", "title": "Decide later", "unavailable": ""}
         ],
         "current": "later",
         "id": "prices",
         "keep_in_mind": "Without prices, nothing can warn you about cost. The number of requests is limited from the start either way.",
         "keys": ["pricing.source_policy"],
         "name": "Prices for buckets",
         "preselected": "self",
         "recommended": "self",
         "text": "For a vault with a bucket, it can estimate what the provider charges. For that it needs public price lists.",
         "title": "Where should this server get prices from?",
         "value": null
        },
        {
         "answer": "Off",
         "answered": false,
         "applies": "A price budget, kept outside config.yaml. Works at once",
         "choices": [
          {"id": "on", "text": "Above the amount you enter.", "title": "Yes", "unavailable": ""},
          {"id": "off", "text": "You keep an eye on it yourself.", "title": "No", "unavailable": ""}
         ],
         "current": "off",
         "id": "cost_warning",
         "keep_in_mind": "It’s an estimate, and your provider’s bill can differ. It only warns, it doesn’t stop anything.",
         "keys": [],
         "name": "Cost warning",
         "preselected": "on",
         "recommended": "on",
         "text": "The server adds up its estimates and tells you when a month gets more expensive than you like.",
         "title": "Should it warn you about the cost?",
         "value": "10"
        },
        {
         "answer": "10 GB",
         "answered": false,
         "applies": "Works at once",
         "choices": [
          {"id": "gb_2", "text": "For a small disk.", "title": "2 GB", "unavailable": ""},
          {"id": "gb_10", "text": "Fine for most.", "title": "10 GB", "unavailable": ""},
          {"id": "gb_50", "text": "For many photos and videos.", "title": "50 GB", "unavailable": ""}
         ],
         "current": "gb_10",
         "id": "previews",
         "keep_in_mind": "This comes on top of your files. When it’s full, what nobody has opened for longest goes first.",
         "keys": ["caching.max_size_mb"],
         "name": "Room for previews",
         "preselected": "gb_10",
         "recommended": "gb_10",
         "text": "Small pictures and converted videos are kept, encrypted, so that they open quickly.",
         "title": "How much room may previews take?",
         "value": null
        },
        {
         "answer": "Six years",
         "answered": false,
         "applies": "Works at once",
         "choices": [
          {"id": "year_1", "text": "Enough to look something up.", "title": "One year", "unavailable": ""},
          {"id": "years_6", "text": "What some laws ask of organizations.", "title": "Six years", "unavailable": ""}
         ],
         "current": "years_6",
         "id": "history",
         "keep_in_mind": "It has no size limit, and it lies in the server’s database.",
         "keys": ["auditing.trail.retention_days"],
         "name": "History",
         "preselected": "years_6",
         "recommended": "years_6",
         "text": "It records sign-ins, links, deletions and changes, and shows if somebody has tampered with it.",
         "title": "How long should the history be kept?",
         "value": null
        }
       ],
       "title": "Cost and disk space"
      },
      {
       "facts": [
        {"keys": [], "text": "A vault has no size limit until you set one in its settings."},
        {"keys": ["preview.media.remote"], "text": "Opening a file that is only in the bucket downloads all of it, and the provider bills that."}
       ],
       "id": "vault",
       "questions": [
        {
         "answer": "Admin Default Vault, on this server",
         "answered": false,
         "applies": "",
         "choices": [
          {"id": "disk", "text": "Encrypted on its own disk. Nothing else to set up.", "title": "On this server", "unavailable": ""},
          {"id": "bucket", "text": "Also with a provider such as AWS or Cloudflare R2. You need an account there.", "title": "In a bucket as well", "unavailable": ""}
         ],
         "current": "disk",
         "id": "vault",
         "keep_in_mind": "This disk then holds the only copy. If it fails, the files are gone unless you back them up. You can add a bucket to this vault at any time.",
         "keys": [],
         "name": "First vault",
         "preselected": "disk",
         "recommended": "disk",
         "text": "A vault is an encrypted place for files, with its own key. Yours is called “Admin Default Vault”. You can add more later.",
         "title": "Where should your first vault keep its files?",
         "value": null
        }
       ],
       "title": "Your first vault"
      },
      {
       "facts": [
        {"keys": ["secrets.require_hardware"], "text": "The server’s own keys can be tied to a security chip, so that a stolen disk doesn’t open them."},
        {"keys": ["vaults.tpm_retention_window", "vaults.s3.tpm_retention_window"], "text": "The key of a deleted vault is kept for 90 days, or 180 if it had a bucket."}
       ],
       "id": "breaks",
       "questions": [
        {
         "answer": "Not backed up yet",
         "answered": false,
         "applies": "Not a setting: something to do once, and again after a key changes",
         "choices": [
          {"id": "desktop", "text": "Saves them to your 1Password and can remind you when there are new ones.", "title": "With Vaulthalla Desktop", "unavailable": ""},
          {"id": "command", "text": "Writes files that only your own GPG key opens.", "title": "With a command", "unavailable": ""},
          {"id": "later", "text": "Stays on the list at the end.", "title": "Later", "unavailable": ""}
         ],
         "current": "",
         "id": "keys",
         "keep_in_mind": "The keys never pass through the web console. As soon as the backup is made, it shows up here.",
         "keys": [],
         "name": "Backup of your keys",
         "preselected": "",
         "recommended": "",
         "text": "Your files are encrypted with keys that only this machine can open. If it breaks, a copy of the files is worth nothing without them.",
         "title": "How do you want to back up your keys?",
         "value": null
        },
        {
         "answer": "Off",
         "answered": false,
         "applies": "Set for each vault, not in config.yaml. Works at once",
         "choices": [
          {"id": "no", "text": "A changed file replaces the old one.", "title": "No", "unavailable": ""},
          {"id": "last_10", "text": "For documents people change often. Takes more room.", "title": "The last 10", "unavailable": ""}
         ],
         "current": "no",
         "id": "versions",
         "keep_in_mind": "A vault is not a backup: earlier versions lie on the same disk. For a backup, copy the database, the server’s folder and the keys to another place.",
         "keys": [],
         "name": "Earlier versions",
         "preselected": "no",
         "recommended": "no",
         "text": "Each time a file changes, the server can keep the one before it.",
         "title": "Keep earlier versions of files?",
         "value": null
        }
       ],
       "title": "If this server breaks"
      }
     ],
     "total": 14,
     "vault_id": 1
    }
    """#
}
#endif
