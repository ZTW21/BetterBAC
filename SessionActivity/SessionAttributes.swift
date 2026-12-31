import ActivityKit
import Foundation

struct SessionAttributes: ActivityAttributes {
    typealias ContentState = BACReading
    let sessionID: UUID
}
