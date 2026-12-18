// ASFXFileLog — diagnostic file logging for iTunesStoreFix7.
//
// The target device has no /var/log/syslog, so NSLog output is unreachable.
// Every diagnostic line is therefore also appended (timestamped) to
// /var/mobile/iTunesStoreFix7.log, which can be read over SSH with:
//   cat /var/mobile/iTunesStoreFix7.log
//
// /var/mobile is owned by the mobile user; both MobileStore and
// itunesstored run as mobile. The file is created mode 0666 so either
// process can append regardless of which created it first. Failures are
// ignored silently — logging must never break the host app.

#import <Foundation/Foundation.h>

// Formats like NSLog, sends the line to NSLog AND appends a timestamped
// copy to /var/mobile/iTunesStoreFix7.log.
void ASFXFileLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
