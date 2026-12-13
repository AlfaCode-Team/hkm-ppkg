<?php

/*
 * The `php -S` router for the tree fixture's repository.
 *
 * Two jobs. Static files — packages.json and the dists — fall through to the
 * built-in server by returning false. A POST is a `notify-batch` notification,
 * and the point of this script: the method, the URI, the content type and the
 * exact body are appended to $NOTIFY_LOG so the two tools' notifications can
 * be compared byte for byte. Composer's batching and body shape are not
 * guessable, which is why they are recorded here rather than asserted from
 * reading its source.
 */

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    return false;
}

$log = getenv('NOTIFY_LOG');
if ($log !== false && $log !== '') {
    file_put_contents($log, sprintf(
        "POST %s\nContent-Type: %s\n%s\n",
        $_SERVER['REQUEST_URI'],
        $_SERVER['CONTENT_TYPE'] ?? '(none)',
        file_get_contents('php://input')
    ), FILE_APPEND);
}

header('Content-Type: application/json');
echo '{}';
