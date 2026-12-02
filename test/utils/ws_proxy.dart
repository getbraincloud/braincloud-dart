import 'dart:async';
import 'dart:io';


class WebSocketProxy {
  final String remoteServerUrl;
  late HttpServer _proxyServer;
  WebSocket? _clientSocket;

  WebSocketProxy(this.remoteServerUrl);

  /// Starts the proxy server on a specified port and returns the WebSocket
  /// connected to the local client.
  // Must be awaited: the client can't connect before the bind completes.
  // IPv4 loopback explicitly - 'localhost' can resolve to ::1 first on Windows.
  Future<void> startProxy({int port = 8080}) async {
    _proxyServer = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    print('Proxy server running on ws://127.0.0.1:$port');

    // Listen for incoming WebSocket connections from the client
    _proxyServer.transform(WebSocketTransformer()).listen((WebSocket clientSocket) async {
      print(' Client connected to proxy');
      _clientSocket = clientSocket;

      // Connect to the remote WebSocket server
      try {
        final actualServerSocket = await WebSocket.connect(remoteServerUrl);
        print('Proxy connected to actual WebSocket server');

        // Forward messages from client to actual server
        clientSocket.listen(
          (message) {
            print('Message from client to actual server: $message');
            actualServerSocket.add(message);
          },
          onError: (error) {
            print('Error on client socket: $error');
            actualServerSocket.close();
          },
          onDone: () {
            print('Client socket closed');
            actualServerSocket.close();
          },
        );

        // Forward messages from actual server to client
        actualServerSocket.listen(
          (message) {
            print('Message from actual server to client: $message');
            clientSocket.add(message);
          },
          onError: (error) {
            print('Error on actual server socket: $error');
            clientSocket.close();
          },
          onDone: () {
            print('Actual server socket closed');
            clientSocket.close();
          },
        );

        // Return the WebSocket connection with the client
        // return _clientSocket;
      } catch (error) {
        print('Failed to connect to actual WebSocket server: $error');
        clientSocket.close();
      }
    });

  }

  /// Closes the proxy server and associated sockets
  Future<void> stopProxy() async {
    print('Stopping proxy server...');
    await _proxyServer.close(force: true);
    await _clientSocket?.close();
  }

  /// Simulates a connection drop by closing the client and server connections
  void simulateConnectionDrop() {
    print('Simulating connection drop');
    _clientSocket?.close(); // Close the client connection
  }
}