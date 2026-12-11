import AppKit
import Foundation

/// Single place that presents the official login windows and the funding check sheet,
/// so both the menu-bar popover and the settings window behave identically.
@MainActor
enum LoginCoordinator {
    static func presentLibrary(manager: ReservationManager) {
        LibraryLoginWindowController.shared.presentLogin(
            useOffCampusProxy: manager.shouldUseOffCampusLibraryProxy
        ) { session in
            Task { await manager.handleLibrarySessionCaptured(session) }
        }
    }

    static func presentSports(manager: ReservationManager) {
        SportsLoginWindowController.shared.presentLogin { identity in
            Task { await manager.handleSportsSessionCaptured(identity) }
        }
    }

    static func checkSportsFunding(manager: ReservationManager) {
        EcardBalanceWindowController.shared.presentBalanceCheck { balance in
            manager.settings.updateSportsFunding(
                amount: balance,
                rawText: balance,
                source: .ecardPortal
            )
        }
    }

    /// 二次验证登录（官方 CAS 页面；完成后会话与设备指纹一并同步回应用）。
    static func presentSMSLogin(manager: ReservationManager) {
        let account = manager.authManager.readCredentials()?.effectiveCASAccount
            ?? manager.authManager.readCredentials()?.campusCardNumber
            ?? ""
        SMSLoginWindowController.shared.present(account: account) { success in
            Task { @MainActor in
                guard success else { return }
                manager.clearSecondFactorFlag()
                if let identity = await EhallSessionProbe.resolveIdentity().identity {
                    await manager.handleSportsSessionCaptured(identity)
                } else {
                    await manager.refreshSports(allowAutoLogin: false)
                    await manager.refreshMyReservations()
                }
            }
        }
    }

    /// Open only the order that the user selected or the submission response identified.
    private static var preparingPayment = false

    static func presentSportsPayment(manager: ReservationManager, orderID: String, onChooseOrder: @escaping () -> Void) {
        guard !preparingPayment, !PaymentWindowController.shared.focusIfOpen(orderID: orderID) else { return }
        let owner = manager.currentPaymentOwner
        preparingPayment = true
        Task { @MainActor in
            defer { preparingPayment = false }
            guard owner != nil, manager.currentPaymentOwner == owner else { return }
            do {
                let context = try await manager.preparePayment(orderID: orderID)
                guard manager.currentPaymentOwner == owner, context.owner == owner else { return }
                PaymentWindowController.shared.present(
                    order: context.order,
                    quote: context.quote,
                    channel: context.channel,
                    account: context.account,
                    password: context.password
                ) { state in
                    Task { await manager.finishPaymentFlow(orderID: context.order.id, owner: context.owner, state: state) }
                }
            } catch SportsPaymentError.noUnpaidOrder {
                guard manager.currentPaymentOwner == owner else { return }
                manager.notePaymentError(SportsPaymentError.noUnpaidOrder)
                onChooseOrder()
                await manager.refreshMyReservations()
            } catch {
                guard manager.currentPaymentOwner == owner else { return }
                manager.notePaymentError(error)
            }
        }
    }

    static func openPortal(manager: ReservationManager, target: ReservationPortalTarget) {
        PortalWindowController.shared.open(target: target, behavior: manager.settings.linkOpenBehavior)
    }
}
