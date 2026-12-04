import Foundation

// Maps each question of the installer (the arguments, in order) to its GoogleSignInQuestion and checks the order:
// wanted, hasCloudAccount, consoleDone, retry, otherAccount. A text that the app does not know shows the generic
// pop-up of a yes or no question, so each EU_Q_* text of install.sh must be in the table.
let expected: [GoogleSignInQuestion] = [.wanted, .hasCloudAccount, .consoleDone, .retry, .otherAccount]
let prompts = Array(CommandLine.arguments.dropFirst())
var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)")
    if !ok { failures += 1 }
}
check("install.sh has \(expected.count) questions", prompts.count == expected.count)
for (index, prompt) in prompts.enumerated() where index < expected.count {
    check("the app knows the question \"\(prompt)\"", GoogleSignInQuestion(prompt: prompt) == expected[index])
}
check("a text of another step is not a question of this one", GoogleSignInQuestion(prompt: "Do you accept the Anaconda license? (y/n)") == nil)
exit(failures == 0 ? 0 : 1)
