//
//  AuthenticationViewModel.swift
//  Milao
//
//  Created by Gautam Bansal on 03/11/25.
//

import Foundation
import FirebaseCore
import FirebaseAuth
import GoogleSignIn
import GoogleSignInSwift
import FirebaseDatabase
internal import Combine
import CryptoKit
import AuthenticationServices
import UIKit
internal import System

enum AuthenticationState {
    case unauthenticated
    case authenticating
    case authenticated
}

enum AuthenticationFlow {
    case login
    case signUp
}

@MainActor
class AuthenticationViewModel: ObservableObject {
    @Published var flow: AuthenticationFlow = .login
    
    @Published var isValid: Bool = false
    @Published var authenticationState: AuthenticationState = .unauthenticated
    @Published var user: User?
    @Published var errorMessage: String = ""
    @Published var displayName: String = ""
    
    private var currentNonce: String?
    
    init() {
        registerAuthStateHandler()
    }
    
    private var authStateHandle: AuthStateDidChangeListenerHandle?
    
    func registerAuthStateHandler(){
        if authStateHandle == nil {
            authStateHandle = Auth.auth().addStateDidChangeListener { auth, user in
                self.user = user
                self.authenticationState = user == nil ? .unauthenticated : .authenticated
                self.displayName = user?.displayName ?? "(unknown)"
            }
        }
    }
    
    
    private func wait() async {
        do {
            print("Wait")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            print("Done")
        }
        catch { }
    }
    
    func reset(){
        flow = .login
    }
}

func removeID(_ id: String, from parentRef: DatabaseReference) {
    parentRef.getData { error, snapshot in
        guard error == nil else { return }

        // Read as array (Firebase will convert 0,1,2,… keys back to [String])
        var arr = snapshot?.value as? [String] ?? []

        // Remove the target ID
        arr.removeAll { $0 == id }

        // Write the updated array back
        parentRef.setValue(arr)
    }
}

extension AuthenticationViewModel {
    
    func signOut(){
        do {
            UserDefaults.standard.removeObject(forKey: "userID")
            UserDefaults.standard.removeObject(forKey: "memberLocation")
            try Auth.auth().signOut()
        } catch {
            print(error)
            errorMessage = error.localizedDescription
        }
    }
    func deleteAccount() async -> Bool {
        do {
            Task {
                let ref = Database.database().reference()
                ref.child("users").child(user?.uid ?? "").child("eventIDs").getData { error, snapshot in
                    guard error == nil else { return }
                    
                    var arr = snapshot?.value as? [String] ?? []
                    
                    for eventId in arr {
                        removeID(self.user?.uid ?? "", from: ref.child("events").child(eventId).child("memberIDs"))
                    }
                }
                try await ref.child("users").child(user?.uid ?? "").removeValue()
                try await user?.delete()
                UserDefaults.standard.removeObject(forKey: "userID")
                UserDefaults.standard.removeObject(forKey: "memberLocation")
            }
            try Auth.auth().signOut()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

enum AuthenticationError: Error {
    case tokenError(message: String)
}

extension AuthenticationViewModel {
    func signInWithGoogle() async -> Bool {
        guard let clientID = FirebaseApp.app()?.options.clientID else{
            fatalError("No client ID found in Firebase configuration")
        }
        let config = GIDConfiguration(clientID: clientID)
        GIDSignIn.sharedInstance.configuration = config
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene, let window = windowScene.windows.first, let rootViewController = window.rootViewController else {
            print("There is no root view controller")
            return false
        }
        do {
            let userAuthentication = try await GIDSignIn.sharedInstance.signIn(withPresenting: rootViewController)
            let user = userAuthentication.user
            guard let idToken = user.idToken else {
                throw AuthenticationError.tokenError(message: "ID token missing")
            }
            let accessToken = user.accessToken
            let credential = GoogleAuthProvider.credential(withIDToken: idToken.tokenString, accessToken: accessToken.tokenString)
            let result = try await Auth.auth().signIn(with: credential)
            let firebaseUser = result.user
            print("User \(firebaseUser.uid) signed in with email \(firebaseUser.email ?? "unknown")")
            return true
        } catch {
            print(error.localizedDescription)
            errorMessage = error.localizedDescription
            return false
        }
    }
}


//MARK: Sign In with Apple

extension AuthenticationViewModel {

    private func randomNonceString(length: Int = 32) -> String {
      precondition(length > 0)
      var randomBytes = [UInt8](repeating: 0, count: length)
      let errorCode = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
      if errorCode != errSecSuccess {
        fatalError(
          "Unable to generate nonce. SecRandomCopyBytes failed with OSStatus \(errorCode)"
        )
      }

      let charset: [Character] =
        Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")

      let nonce = randomBytes.map { byte in
        // Pick a random character from the set, wrapping around if needed.
        charset[Int(byte) % charset.count]
      }

      return String(nonce)
    }

    @available(iOS 13, *)
    private func sha256(_ input: String) -> String {
      let inputData = Data(input.utf8)
      let hashedData = SHA256.hash(data: inputData)
      let hashString = hashedData.compactMap {
        String(format: "%02x", $0)
      }.joined()

      return hashString
    }
    
    private func displayName(from credential: ASAuthorizationAppleIDCredential) -> String {
        if let components = credential.fullName {
            let formatter = PersonNameComponentsFormatter()
            let formatted = formatter.string(from: components).trimmingCharacters(in: .whitespacesAndNewlines)
            if !formatted.isEmpty {
                return formatted
            }
        }
        if let email = credential.email, !email.isEmpty {
            return email
        }
        return ""
    }
    
    func updateDisplayName(for user: User, with appleIDCredential: ASAuthorizationAppleIDCredential, force: Bool = false) async {
        if let currentDisplayName = Auth.auth().currentUser?.displayName, !currentDisplayName.isEmpty{
            //We dont override existing one.
        } else {
            if !displayName(from: appleIDCredential).isEmpty {
                let changeRequest = user.createProfileChangeRequest()
                changeRequest.displayName = displayName(from: appleIDCredential)
                do {
                    try await changeRequest.commitChanges()
                    self.displayName = Auth.auth().currentUser?.displayName ?? ""
                    user.displayName = self.displayName
                } catch {
                    print("Unable to update user's display name: \(error.localizedDescription)")
                    errorMessage = error.localizedDescription
                }
                
                let ref = Database.database().reference()
                do {try await ref.child("users").child(user.uid).setValue(Member(from: user).toFirebaseDict())}
                catch {print(error.localizedDescription)}
            }
        }
        
        
        UserDefaults.standard.set(user.uid, forKey: "userID")
        
        // Await the username from the database and update published property
        let name = await fetchUsernameOnce(userID: user.uid)
        self.displayName = name
        
        UserDefaults.standard.set(name, forKey: "username")
    }
    
    // Async version that awaits Firebase getData() and returns a String
    func fetchUsernameOnce(userID: String) async -> String {
        let ref = Database.database().reference()
        do {
            let snapshot = try await ref.child("users").child(userID).child("name").getData()
            if let username = snapshot.value as? String {
                return username
            } else {
                return ""
            }
        } catch {
            print("Error getting data: \(error)")
            return ""
        }
    }
    
    func handleSignInWithAppleRequest(_ request: ASAuthorizationAppleIDRequest) {
        request.requestedScopes = [.fullName]
        let nonce = randomNonceString()
        currentNonce = nonce
        request.nonce = sha256(nonce)
    }
    
    func handleSignInWithAppleCompletion(_ result: Result<ASAuthorization, Error>) {
        if case .failure(let failure) = result {
            errorMessage = failure.localizedDescription
        } else if case .success(let success) = result {
            if let appleIDCredential = success.credential as? ASAuthorizationAppleIDCredential {
                guard let nonce = currentNonce else {
                    fatalError("Invalid state: login callback received, but no login request sent")
                }
                guard let appleIDToken = appleIDCredential.identityToken else {
                    print("Unable to fetch identity token.")
                    return
                }
                guard let idTokenString = String(data: appleIDToken, encoding: .utf8) else {
                    print("Unable to serialise token string from data: \(appleIDToken.debugDescription)")
                    return
                }
                
                // Provide fullName as required by the API.
                let credential = OAuthProvider.appleCredential(
                    withIDToken: idTokenString,
                    rawNonce: nonce,
                    fullName: appleIDCredential.fullName
                )
                // If your FirebaseAuth version doesn’t have this API, fallback:
                // let credential = ASAuthorizationAppleIDProvider.credential(withIDToken: idTokenString, rawNonce: nonce)

                Task {
                    do {
                        let result = try await Auth.auth().signIn(with: credential)
                        await updateDisplayName(for: result.user, with: appleIDCredential)
                    } catch {
                        print("Error authenticating: \(error.localizedDescription)")
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}

