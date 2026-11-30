// libFuzzer harness for SingleApplication's primary-instance local-socket protocol.
//
// The primary instance listens on a QLocalServer that ANY local process can connect to; the bytes a
// client writes are parsed by SingleApplicationPrivate's readyRead state machine
// (readMessageHeader -> readInitMessageBody -> readMessageHeader -> slotDataAvailable, plus
// slotClientConnectionClosed on disconnect).  This harness runs one primary SingleApplication
// in-process (created once) and, per input, connects a raw QLocalSocket client and plays the input
// into it, pumping the event loop between writes so the server parses each chunk.
//
// Input layout:
//   byte 0  flags
//           bit0     send a VALID init handshake first (header + init body with the real server name
//                    and a correct CRC16) so the fuzzer reaches the connected/message stages
//           bit1-2   connection type in that handshake (0 invalid, 1 new, 2 secondary, 3 reconnect)
//           bit3     from the receivedMessage slot, abort the client and re-enter the event loop
//                    (an app reacting to a message by dropping the sender — upstream issue #138;
//                    reaches the ack-on-removed-connection path fixed in 3650975e56)
//   rest    chunks: [len:1][len bytes], written one by one with the event loop pumped in between
//
// State kept across inputs, on purpose: the primary SingleApplication (QSharedMemory block + listening
// QLocalServer). Each input uses its own client connection; on disconnect the server deletes its
// socket and removes it from connectionMap (DeferredDelete is flushed before returning), so no
// per-input state survives into the next input.
#include <singleapplication.h>

#include <QByteArray>
#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDataStream>
#include <QLocalSocket>

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <unistd.h>

static SingleApplication *g_app = nullptr;
static QString g_serverName;
static QLocalSocket *g_client = nullptr;
static bool g_abortOnMessage = false;

static void pump(int rounds = 3) {
  for (int i = 0; i < rounds; i++)
    QCoreApplication::processEvents(QEventLoop::AllEvents, 1);
  QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
}

static void initOnce() {
  static int argc = 1;
  static char arg0[] = "fuzz_local_socket";
  static char *argv[] = {arg0, nullptr};
  // A per-process application name keeps parallel fuzzer processes from sharing one primary.
  const QString appName = QStringLiteral("safuzz-%1").arg(getpid());
  QCoreApplication::setApplicationName(appName);
  g_app = new SingleApplication(argc, argv, false,
                                SingleApplication::Mode::System |
                                    SingleApplication::Mode::ExcludeAppPath |
                                    SingleApplication::Mode::ExcludeAppVersion |
                                    SingleApplication::Mode::SecondaryNotification);
  if (!g_app->isPrimary()) {
    fprintf(stderr, "fuzz_local_socket: could not become the primary instance\n");
    abort();
  }
  // Same derivation as SingleApplicationPrivate::genBlockServerName() for these modes (no org,
  // no domain, no user data, no version, no path, no user).
  QCryptographicHash h(QCryptographicHash::Sha256);
  h.addData("SingleApplication", 17);
  h.addData(appName.toUtf8());
  g_serverName = QString::fromUtf8(h.result().toBase64().replace("/", "_"));

  QObject::connect(g_app, &SingleApplication::receivedMessage, [](quint32, QByteArray) {
    if (g_abortOnMessage && g_client)
      g_client->abort();
    pump(1);
  });
}

static void writeChunk(QLocalSocket &s, const QByteArray &b) {
  s.write(b);
  s.flush();
  pump();
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  if (!g_app)
    initOnce();
  if (size < 1)
    return -1;

  const uint8_t flags = data[0];
  data++;
  size--;
  g_abortOnMessage = (flags & 8) != 0;

  QLocalSocket s;
  g_client = &s;
  s.connectToServer(g_serverName);
  if (!s.waitForConnected(1000)) {
    fprintf(stderr, "fuzz_local_socket: connect failed: %s\n", qPrintable(s.errorString()));
    abort();
  }
  pump();

  if (flags & 1) {
    // The init body exactly as SingleApplicationPrivate::connectToPrimary() writes it.
    QByteArray body;
    QDataStream w(&body, QIODevice::WriteOnly);
    w.setVersion(QDataStream::Qt_5_6);
    w << g_serverName.toLatin1() << quint8((flags >> 1) & 3) << quint32(7);
    w << qChecksum(body.constData(), static_cast<uint>(body.length()));
    QByteArray header;
    QDataStream hw(&header, QIODevice::WriteOnly);
    hw.setVersion(QDataStream::Qt_5_6);
    hw << quint64(body.length());
    writeChunk(s, header);
    writeChunk(s, body);
  }

  while (size > 0) {
    size_t len = data[0];
    data++;
    size--;
    if (len > size)
      len = size;
    if (s.state() == QLocalSocket::ConnectedState)
      writeChunk(s, QByteArray(reinterpret_cast<const char *>(data), static_cast<int>(len)));
    data += len;
    size -= len;
  }

  s.disconnectFromServer();
  pump(5);
  g_client = nullptr;
  return 0;
}
