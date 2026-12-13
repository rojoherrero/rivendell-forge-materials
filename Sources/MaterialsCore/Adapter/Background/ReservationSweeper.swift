import Foundation
import Logging
import ServiceLifecycle

/// Periodically sweeps expired `reserved` material reservations back into `available_qty`.
public struct ReservationSweeper: Service, Sendable {
    private let service: MaterialsService
    private let interval: Duration
    private let logger: Logger

    public init(
        service: MaterialsService,
        interval: Duration = .seconds(5),
        logger: Logger = Logger(label: "materials.sweeper")
    ) {
        self.service = service
        self.interval = interval
        self.logger = logger
    }

    public func run() async throws {
        await cancelWhenGracefulShutdown {
            while !Task.isCancelled {
                do {
                    let expired = try await service.expireOverdueReservations()
                    if expired > 0 {
                        logger.info("expired overdue reservations", metadata: ["count": "\(expired)"])
                    }
                } catch {
                    if !Task.isCancelled {
                        logger.error("reservation sweep failed", metadata: ["error": "\(error)"])
                    }
                }

                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
            }
        }
        logger.info("reservation sweeper stopped gracefully")
    }
}
