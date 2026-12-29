<?php

/**
 * The fixture repository's server, for `php -S 127.0.0.1:<port> router.php`.
 *
 * It exists for ONE header. PHP's built-in server sends no `Last-Modified` and
 * no `ETag` for a static file, so Composer caches a repository document with no
 * validator attached and has to re-request it unconditionally. Offline mode
 * then refuses that request — and the suite would have recorded "Composer
 * cannot resolve offline from a warm cache", which is false, and false in the
 * most load-bearing place: `HttpDownloader::startJob`'s disabled branch answers
 * **304 Not Modified** to a request carrying `If-Modified-Since` and cancels
 * only the rest, which is exactly how an offline `composer update` resolves
 * from cache at all.
 *
 * So: a validator on every response, and a real 304 for a conditional request.
 * Nothing else here is interesting.
 */

$root = $_SERVER['DOCUMENT_ROOT'] ?? getcwd();
$path = parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH) ?? '/';

$file = realpath($root . $path);
// A test fixture on loopback, but a server that will serve any path its URL
// spells is not a thing to leave lying in a repository.
if ($file === false || !is_file($file) || !str_starts_with($file, realpath($root) . DIRECTORY_SEPARATOR)) {
    http_response_code(404);
    header('Content-Type: text/plain');
    echo "not found\n";

    return true;
}

$mtime = filemtime($file);
header('Last-Modified: ' . gmdate('D, d M Y H:i:s', $mtime) . ' GMT');
header('ETag: "' . md5_file($file) . '"');

$since = $_SERVER['HTTP_IF_MODIFIED_SINCE'] ?? null;
if ($since !== null && ($at = strtotime($since)) !== false && $at >= $mtime) {
    http_response_code(304);

    return true;
}

header('Content-Type: ' . (str_ends_with($file, '.json') ? 'application/json' : 'application/zip'));
header('Content-Length: ' . filesize($file));
readfile($file);

return true;
