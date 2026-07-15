import Foundation
import Testing
@testable import ProxyPulseCore

@Suite("Probe classifier")
struct ProbeClassifierTests {
    private struct HTTPFixture: Decodable {
        let status: Int
        let location: String?
        let expected: String
    }

    @Test("HTTP fixture maps each status to its precise semantic class")
    func httpStatuses() throws {
        let data = FixtureSupport.text(nil, "http-statuses.json").data(using: .utf8)!
        let fixtures = try JSONDecoder().decode([HTTPFixture].self, from: data)
        for fixture in fixtures {
            let outcome = ProbeClassifier.classify(statusCode: fixture.status, location: fixture.location)
            #expect(category(of: outcome) == fixture.expected, "status \(fixture.status)")
            #expect(outcome.pathReachable)
        }
    }

    @Test("URL errors map to transport stages")
    func urlErrors() {
        #expect(ProbeClassifier.classify(urlError: URLError(.cannotFindHost)) == .dnsFailure)
        #expect(ProbeClassifier.classify(urlError: URLError(.dnsLookupFailed)) == .dnsFailure)
        #expect(ProbeClassifier.classify(urlError: URLError(.timedOut)) == .timeout)
        #expect(ProbeClassifier.classify(urlError: URLError(.cannotConnectToHost)) == .connectionRefused)
        #expect(ProbeClassifier.classify(urlError: URLError(.secureConnectionFailed)) == .tlsFailure)
        #expect(ProbeClassifier.classify(urlError: URLError(.networkConnectionLost)) == .connectionLost)
        #expect(ProbeClassifier.classify(urlError: URLError(.notConnectedToInternet)) == .offline)
        #expect(ProbeClassifier.classify(urlError: URLError(.cancelled)) == .cancelled)
    }

    @Test("service concerns remain distinct from path reachability")
    func serviceConcern() {
        #expect(!ProbeOutcome.success(status: 204).requiresAttention)
        #expect(!ProbeOutcome.authenticationRequired(status: 401).requiresAttention)
        #expect(ProbeOutcome.accessRestricted(status: 403).requiresAttention)
        #expect(ProbeOutcome.rateLimited(status: 429).requiresAttention)
        #expect(ProbeOutcome.upstreamError(status: 503).requiresAttention)
        #expect(ProbeOutcome.upstreamError(status: 503).pathReachable)
    }

    private func category(of outcome: ProbeOutcome) -> String {
        switch outcome {
        case .success: return "success"
        case .redirected: return "redirected"
        case .regionRestricted: return "regionRestricted"
        case .authenticationRequired: return "authenticationRequired"
        case .accessRestricted: return "accessRestricted"
        case .endpointMismatch: return "endpointMismatch"
        case .rateLimited: return "rateLimited"
        case .upstreamError: return "upstreamError"
        case .clientError: return "clientError"
        case .unexpectedHTTPStatus: return "unexpectedHTTPStatus"
        case .dnsFailure: return "dnsFailure"
        case .timeout: return "timeout"
        case .connectionRefused: return "connectionRefused"
        case .tlsFailure: return "tlsFailure"
        case .connectionLost: return "connectionLost"
        case .offline: return "offline"
        case .cancelled: return "cancelled"
        case .transportFailure: return "transportFailure"
        }
    }
}
