package com.usagelimits.providers

import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.net.URLDecoder

/**
 * Sends one request line to the loopback listener on [port], as a browser or another local
 * app would, and returns the HTTP status it answered with, or null when nothing answered.
 *
 * Returns only after the listener has closed the connection, so consecutive calls reach the
 * listener in the order they are made.
 */
fun sendLoopback(port: Int, requestLine: String): Int? = runCatching {
    Socket(InetAddress.getByName("127.0.0.1"), port).use { socket ->
        socket.getOutputStream().write("$requestLine\r\n\r\n".toByteArray())
        socket.getOutputStream().flush()
        socket.getInputStream().readBytes().toString(Charsets.UTF_8)
            .substringBefore("\r\n").split(' ').getOrNull(1)?.toIntOrNull()
    }
}.getOrNull()

/** Whether [port] can be bound again, i.e. the sign-in released its listener. */
fun loopbackPortIsFree(port: Int): Boolean = runCatching {
    ServerSocket(port, 1, InetAddress.getByName("127.0.0.1")).close()
}.isSuccess

/** The decoded query parameters of an authorization URL. */
fun queryParameters(url: String): Map<String, String> =
    URI(url).rawQuery.split('&').associate { pair ->
        pair.substringBefore('=') to URLDecoder.decode(pair.substringAfter('='), "UTF-8")
    }
