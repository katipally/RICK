import RHome
import SwiftUI

extension NotchViewModel {
    /// Opens the panel on setup. Nothing auto-closes it until `finishOnboarding`, so a system prompt or System Settings taking focus loses no progress.
    func beginOnboarding() {
        onboardingStep = OnboardingProgress.saved() ?? .welcome
        isOnboarding = true
        open(on: .chats)
    }

    /// Finishing and skipping both count as done, so setup never opens again by itself. Without a model there is nothing to finish: setup goes to the model step, and from there closes unfinished.
    func finishOnboarding(core: RickCore?) {
        if let core, core.selectedModel == nil {
            if onboardingStep == .brain { close() } else { onboardingStep = .brain }
            return
        }
        if let core, !core.onboardingCompleted {
            do { try core.completeOnboarding() } catch { RickLog.error("Could not save that setup is finished: \(error.localizedDescription)") }
        }
        OnboardingProgress.save(nil)
        isOnboarding = false
    }

    /// Setup fits the display like the other tabs, and never grows past what the display leaves below the menu bar.
    var onboardingSize: CGSize {
        typealias Panel = NotchMetrics.Panel
        let width = screenFrame.width * Panel.widthShare, height = screenFrame.height * Panel.onboardingHeightShare
        return CGSize(width: min(max(width, Panel.onboardingWidth.lowerBound), Panel.onboardingWidth.upperBound),
                      height: min(max(height, Panel.onboardingHeight.lowerBound), Panel.onboardingHeight.upperBound, panelMaxHeight))
    }
}

/// Stands in for the tab header during setup. The middle stays clear for the camera.
struct NotchOnboardingHeader: View {
    let vm: NotchViewModel
    let skip: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Text("Set Up Rick").font(.rickRow).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: vm.closedNotchSize.width + NotchMetrics.headerCameraReserve)
            Button("Skip setup", action: skip).buttonStyle(.rick(.ghost, size: .compact)).foregroundStyle(Color.rickLink).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(width: max(0, vm.currentOpenContentSize.width - 2 * NotchMetrics.bodyInset))
        .padding(.top, RickSpacing.hair)
    }
}
