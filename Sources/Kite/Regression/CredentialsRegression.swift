#if DEBUG
import AppKit
import WebKit

/// Regression tests: passwords, autofill, passkeys, sign-in sync, import (see Regression.swift). The cases are in the
/// Credentials… files beside this one.
@MainActor
enum CredentialsRegression {
    static let group = RegressionGroup(name: "credentials", cases:
        CredentialsPasswords.cases + CredentialsImport.cases + CredentialsSync.cases + CredentialsPasskeys.cases + CredentialsPasswords.last)
}
#endif
