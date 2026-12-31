# Content sync verification

The simulator suites exercise isolated SQLite files, preference ordering, process
locks, failure recovery and Watch wire handling. They do not establish that
CloudKit stopped exporting or that WatchConnectivity delivered on real hardware.

Use signed builds on two devices with disposable test content. Keep a third device
offline for the delayed-delivery case. Include a paired Watch for capture checks.

1. Open Settings → General. Content sync starts enabled when no preference exists.
   Start a conversation and attach a photo. Confirm the conversation and photo
   arrive on the second device.
2. Turn content sync off. Check the confirmation describes the other devices and
   retained iCloud copies. Wait for the local transition to finish and verify the
   choice arrives on the second device. Existing downloaded content stays usable.
3. On each device, create, edit and delete separate test conversations. Check
   the changes remain on that device. Change a synced setting and check it
   still arrives elsewhere. Credentials keep their existing transport.
4. Repeat the change while a reply is pending and while a Shortcut is running.
   Check the app saves each turn once. A pending sync change must never trigger
   another AI request. Check the switch stays pending until all processes have
   stopped mirroring.
5. Turn sync back on. Check the confirmation explains that changes and deletions
   from other devices can apply here. Verify actual iCloud activity and check
   that edits and attachments arrive without duplicate conversations.
6. Turn sync off again. Check that the app suppresses iCloud account and quota
   warnings while continuing to report local storage failures.
7. With sync off, dictate a message on Watch using on-device transcription on
   the paired phone. Check that the relay works, the Watch sends the message
   once and the resulting conversation stays on the Watch.
8. Deliver file descriptions queued for Watch before turning sync off. They
   should stay out of the conversation while sync is off. Settings delivery
   must still work.
9. Bring the offline device back. Its choice applies when received. A fresh
   install can use the default before account settings arrive.
10. Use “Delete all conversations” with sync off. Deletions stay local until
    sync resumes. Clearing Usage still applies across devices through the
    independent settings cutoff.

For the macOS startup regression, run the signed build with an existing library.
Open Chats and General after iCloud settings initialize. Check that existing
conversations open and the sync control finishes loading. A preference read
failure may leave sync pending, but local reads and saves must still work. The
automated regression uses an isolated conversation store and the production
policy file adapter with a failed defaults flush.

For account sign-out, account changes and backup restoration, use test accounts
and disposable libraries. Verify that a known OFF survives absent settings and
that explicit re-enabling identifies the current iCloud account. Existing cloud
copies and device backups are not erased by this switch. Do not interpret an
already accepted export as a new transfer after the local mirrors were detached.
