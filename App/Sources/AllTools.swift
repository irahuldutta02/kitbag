import Apps
import Authenticator
import Audio
import Blip
import Caffeinate
import Calculator
import Clipboard
import DevTools
import Dictation
import FileShelf
import KeyboardCleaner
import KitbagCore
import Mirror
import ScriptRunner
import Snippets
import SpeedTest
import SystemMonitor
import TypingPractice
import VideoPlayer

/// The one place tools are registered. Add a new tool's descriptor here.
enum AllTools {
  @MainActor static let descriptors: [ToolDescriptor] = [
    FileShelfTool.descriptor,
    ClipboardTool.descriptor,
    AuthenticatorTool.descriptor,
    VideoPlayerTool.descriptor,
    SystemMonitorTool.descriptor,
    SpeedTestTool.descriptor,
    CalculatorTool.descriptor,
    MirrorTool.descriptor,
    ScriptRunnerTool.descriptor,
    CaffeinateTool.descriptor,
    TypingPracticeTool.descriptor,
    KeyboardCleanerTool.descriptor,
    SnippetsTool.descriptor,
    DevToolsTool.descriptor,
    PortManagerTool.descriptor,
    BlipTool.descriptor,
    AudioTool.descriptor,
    AppLauncherTool.descriptor,
    AppsTool.descriptor,
    DictationTool.descriptor,
  ]
}
