// Overwritten at build time by the "Inject Home Assistant credentials" step in
// .github/workflows/build_trio.yml from the HA_URL and HA_TOKEN repository secrets.
// Leave these empty in git.
enum HASecrets {
    static let baseURL = ""
    static let token = ""
}
