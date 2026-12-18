//
//  HermesCloudSheet.swift
//  Conduit
//
//  The agents Hermes Cloud runs for this account (HermesCloudPortal): the
//  portal sign-in, then the list. Picking one hands its address to the
//  sign-in flow, whose native sign-in asks the portal for that agent's
//  grant instead of opening the browser again.
//

import SwiftUI

struct HermesCloudSheet: View {
    /// An agent's dashboard address, picked to connect.
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var portal = HermesCloudPortal.shared
    @StateObject private var signInModel = HermesCloudSignInModel()
    @State private var listing: HermesCloudListing?
    @State private var loading = false
    @State private var signingIn = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                if portal.signedIn {
                    agentsSection
                    Section {
                        Button(AppLocalization.string("Check again")) {
                            Task { await load() }
                        }
                        .disabled(loading)
                        Button(AppLocalization.string("Sign out of Hermes Cloud", table: .connection), role: .destructive) {
                            portal.signOut()
                            listing = nil
                            problem = nil
                        }
                    }
                } else {
                    signedOutSection
                }
                if let problem {
                    Section {
                        Text(verbatim: problem)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Hermes Cloud", table: .connection))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
            }
            .task {
                if portal.signedIn, listing == nil { await load() }
            }
        }
        .sheet(isPresented: $signingIn) {
            WebAuthenticationView(
                url: signInModel.authorizeURL,
                privateSignIn: NativeOAuthBrowserPreference.privateSignIn,
                operation: { try await signInModel.run() },
                onSuccess: { result in
                    listing = result
                    problem = nil
                    signingIn = false
                },
                onError: { error in
                    problem = (error as? LocalizedError)?.errorDescription
                        ?? AppLocalization.string("Please try again.", table: .connection)
                    signingIn = false
                },
                onCancel: { signingIn = false }
            )
            .ignoresSafeArea()
        }
    }

    private var signedOutSection: some View {
        Section {
            Text(AppLocalization.string(
                "Sign in with your Nous account once, and Conduit lists the agents Hermes Cloud runs for you. Pick one to connect, with no address to type.",
                table: .connection
            ))
            .scaledFont(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Button {
                Haptics.selection()
                problem = nil
                signingIn = true
            } label: {
                Label(AppLocalization.string("Sign in with Nous Portal", table: .connection), systemImage: "person.crop.circle.badge.checkmark")
            }
            .accessibilityIdentifier("hermes-cloud.sign-in")
        }
    }

    @ViewBuilder
    private var agentsSection: some View {
        Section {
            if let listing {
                if listing.agents.isEmpty {
                    Text(AppLocalization.string(
                        "This account has no agents on Hermes Cloud yet. Make one in Nous Portal, then check again.",
                        table: .connection
                    ))
                    .foregroundStyle(.secondary)
                }
                ForEach(listing.agents) { agent in
                    agentRow(agent)
                }
            } else if loading {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            }
        } header: {
            if let team = listing?.team {
                Text(verbatim: AppLocalization.string("Your agents on Hermes Cloud, in \(team).", table: .connection))
            } else {
                Text(verbatim: AppLocalization.string("Your agents on Hermes Cloud.", table: .connection))
            }
        }
    }

    private func agentRow(_ agent: HermesCloudAgent) -> some View {
        Button {
            guard let url = agent.url else { return }
            Haptics.selection()
            onPick(url)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "cloud")
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: agent.name)
                        .foregroundStyle(.primary)
                    if let state = agent.stateText {
                        Text(verbatim: state)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if agent.url != nil {
                    Image(systemName: "chevron.right")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(agent.url == nil)
        .accessibilityIdentifier("hermes-cloud.agent.\(agent.id)")
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            listing = try await portal.listAgents()
            problem = nil
        } catch {
            // Signed out meanwhile (here or by the portal): the sheet asks
            // for a sign-in, and a cancelled list says nothing.
            if (error as? HermesCloudError) == .cancelled { return }
            if !portal.signedIn, (error as? HermesCloudError) == .signInEnded {
                listing = nil
            }
            problem = (error as? LocalizedError)?.errorDescription
                ?? AppLocalization.string("Please try again.", table: .connection)
        }
    }
}
