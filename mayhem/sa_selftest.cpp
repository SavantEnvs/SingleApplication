// Functional test driver for SingleApplication (used by mayhem/test.sh; upstream ships no tests).
//
//   sa_selftest <appname> primary <expected-messages>
//       Must become the primary. Prints "PRIMARY isPrimary=1 isSecondary=0", then one line per event:
//       "STARTED" for instanceStarted(), "MSG <instanceId> <hex>" for receivedMessage(); exits after
//       <expected-messages> messages (plus a short delay so the last ack is delivered).
//   sa_selftest <appname> secondary <message>
//       allowSecondary=true: prints "SECONDARY isPrimary=0 isSecondary=1 id=<n>", sends <message> to the
//       primary and prints "SENT <0|1>".
//   sa_selftest <appname> plain
//       allowSecondary=false: the constructor notifies the primary and exits the process with
//       EXIT_SUCCESS; reaching the line after it prints "NOT-EXITED".
#include <singleapplication.h>

#include <QByteArray>
#include <QCoreApplication>
#include <QTimer>
#include <cstdio>
#include <cstdlib>
#include <cstring>

int main(int argc, char **argv) {
  if (argc < 3) {
    fprintf(stderr, "usage: %s <appname> primary|secondary|plain [arg]\n", argv[0]);
    return 2;
  }
  setvbuf(stdout, nullptr, _IONBF, 0);
  QCoreApplication::setApplicationName(QString::fromLocal8Bit(argv[1]));
  const char *mode = argv[2];
  const SingleApplication::Options opts = SingleApplication::Mode::User |
                                          SingleApplication::Mode::ExcludeAppPath |
                                          SingleApplication::Mode::SecondaryNotification;
  int qargc = 1;

  if (!strcmp(mode, "primary")) {
    const int expected = argc > 3 ? atoi(argv[3]) : 1;
    SingleApplication app(qargc, argv, true, opts);
    printf("PRIMARY isPrimary=%d isSecondary=%d\n", app.isPrimary(), app.isSecondary());
    int got = 0;
    QObject::connect(&app, &SingleApplication::instanceStarted, [] { printf("STARTED\n"); });
    QObject::connect(&app, &SingleApplication::receivedMessage, [&](quint32 id, QByteArray msg) {
      printf("MSG %u %s\n", id, msg.toHex().constData());
      // Quit a little later so the ack written for this message reaches the sender first.
      if (++got >= expected)
        QTimer::singleShot(500, &app, &QCoreApplication::quit);
    });
    return app.exec();
  }
  if (!strcmp(mode, "secondary")) {
    SingleApplication app(qargc, argv, true, opts);
    printf("SECONDARY isPrimary=%d isSecondary=%d id=%u\n", app.isPrimary(), app.isSecondary(),
           app.instanceId());
    const QByteArray msg = argc > 3 ? QByteArray::fromHex(argv[3]) : QByteArray();
    printf("SENT %d\n", app.sendMessage(msg) ? 1 : 0);
    return 0;
  }
  if (!strcmp(mode, "plain")) {
    SingleApplication app(qargc, argv, false, opts);
    printf("NOT-EXITED isPrimary=%d\n", app.isPrimary());
    return 3;
  }
  return 2;
}
