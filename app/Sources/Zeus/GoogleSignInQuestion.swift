import Foundation

/// The yes or no questions of the Google sign-in step of the setup (`sign_in_google` in install.sh). The installer sends
/// each as "@@zeus ask google-sign-in <question> (y/n)", and the setup window shows a pop-up that fits the question.
/// The texts must be the same as the EU_Q_* texts of install.sh; app/test/signin-flow checks the table against them.
enum GoogleSignInQuestion: Equatable {
    /// Sign in to Google for EU mode now, or skip.
    case wanted
    /// Did the user already set up Google Cloud with the Apolix email. No: the console opens first.
    case hasCloudAccount
    /// Did the user sign in at the Google Cloud console and accept the terms.
    case consoleDone
    /// The sign-in did not complete: try again.
    case retry
    /// The Google account has no access to the EU project: sign in with another account.
    case otherAccount

    static let consoleURL = URL(string: "https://console.cloud.google.com/")!

    private static let table: [(String, GoogleSignInQuestion)] = [
        ("Sign in to Google for EU mode now?", .wanted),
        ("Did you already set up Google Cloud with your Apolix email?", .hasCloudAccount),
        ("Did you sign in at console.cloud.google.com and accept the terms?", .consoleDone),
        ("Try the Google sign-in again?", .retry),
        ("Sign in with another Google account?", .otherAccount),
    ]

    /// The question of a prompt line of the installer, or nil for a text that this table does not know.
    init?(prompt: String) {
        let text = prompt.trimmingCharacters(in: .whitespaces)
        guard let match = Self.table.first(where: { text.hasPrefix($0.0) }) else { return nil }
        self = match.1
    }
}
