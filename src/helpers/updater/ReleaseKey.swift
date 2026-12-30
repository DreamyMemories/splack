/// The Ed25519 public keys that may sign a Splack update, each as the base64 of 32 bytes.
/// They are compiled into the updater. Nothing at run time can add to or replace them.
///
/// Updates are off while this list is empty. See docs/UPDATES.md before changing it.
enum ReleaseKey {
    static let pinned: [String] = ["a+w2d2133S6SiVcmLLg/IhMAgXxWfxXFpI4AR3SSl5Y="]
}
