#import <ApplicationServices/ApplicationServices.h>
#import <CoreFoundation/CoreFoundation.h>
#import <stdint.h>
#import <sys/types.h>

/// Moves one window to a managed Space through SkyLight's bridged operation, when the OS has it.
void boardMoveWindow(uint32_t windowID, uint64_t spaceID);
/// 1 when the optional SkyLight move operation exists on this macOS.
int boardMoveWindowAvailable(void);
/// Opens a Claude Code draft window on a Space. See claude_draft.m for the return codes.
int64_t boardOpenClaudeDraft(pid_t pid, uint64_t space, CGDirectDisplayID display,
                             AXUIElementRef item, CFArrayRef accessibleWindows, CFArrayRef newSessionTitles);
