import Foundation

public struct DeviceFrameOptions: Decodable, Sendable, Equatable {
    public struct Option: Decodable, Sendable, Equatable, Identifiable {
        public var id: String
        public var modelId: String
        public var modelName: String
        public var colorId: String
        public var colorName: String
    }
    public var selectedId: String?
    public var suggestedId: String?
    public var options: [Option]
}

extension Project {
    /// Official Core-authored IDs. Render maps these IDs to its own artwork and
    /// geometry; a suggestion never changes the project until the caller sets it.
    public func deviceFrameOptions() throws -> DeviceFrameOptions {
        try query("{\"q\":\"device_frame_options\"}", as: DeviceFrameOptions.self)
    }
}
