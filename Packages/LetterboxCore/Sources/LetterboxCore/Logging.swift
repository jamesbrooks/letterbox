import os

public enum Log {
    public static let subsystem = "net.jamesbrooks.letterbox"
    public static let config = Logger(subsystem: subsystem, category: "config")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let auth = Logger(subsystem: subsystem, category: "auth")
    public static let sync = Logger(subsystem: subsystem, category: "sync")
    public static let push = Logger(subsystem: subsystem, category: "push")
    public static let send = Logger(subsystem: subsystem, category: "send")
    public static let contacts = Logger(subsystem: subsystem, category: "contacts")
}
