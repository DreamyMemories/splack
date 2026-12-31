/// Tells the app what an error means for the person at the Mac, whose advice differs from the terminal's.
/// It comes from the typed error and never changes `error`, which the app and scripts already read.
enum ErrorCode: String, Encodable, Sendable {
    case signInTimeout = "sign_in_timeout"
    /// The provider said no. That can be a choice in the browser or a pending admin approval.
    case signInDenied = "sign_in_denied"
    case signedOut = "signed_out"
    case permissionMissing = "permission_missing"
}

extension Output {
    /// `suffix` is for what is only known where the request was made, such as an uncertain delivery.
    init(failure error: any Error, suffix: String = "") {
        self.init()
        fail(error, suffix: suffix)
    }

    /// Always sets both, so a code can never outlive the error it belongs to.
    mutating func fail(_ error: any Error, suffix: String = "") {
        self.error = describe(error) + suffix
        errorCode = errorCodeOf(error)
    }
}
