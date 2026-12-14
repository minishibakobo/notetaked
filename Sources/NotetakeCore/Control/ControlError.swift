import Foundation

public enum ControlError: Error, Equatable {
    case unknownCommand(String)
    case unknownEvent(String)
}
