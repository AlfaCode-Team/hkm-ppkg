<?php
// Serves /api/security-advisories/ from advisories.json; logs the method and the
// number of names each request carried.
$uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
if ($uri === '/api/security-advisories/') {
    $names = [];
    if ($_SERVER['REQUEST_METHOD'] === 'POST') { $names = $_POST['packages'] ?? []; }
    else { $names = $_GET['packages'] ?? []; }
    // Logged AFTER the names are read, and with how many there were: the batch
    // size is a request-level fact no output can show, so the log is where a
    // test can see it.
    file_put_contents(__DIR__ . '/requests.log', $_SERVER['REQUEST_METHOD'] . ' ' . $_SERVER['REQUEST_URI'] . ' names=' . count((array)$names) . "\n", FILE_APPEND);
    $all = json_decode(file_get_contents(__DIR__ . '/advisories.json'), true);
    $out = ['advisories' => []];
    foreach ((array)$names as $n) { if (isset($all['advisories'][$n])) $out['advisories'][$n] = $all['advisories'][$n]; }
    header('Content-Type: application/json');
    echo json_encode($out);
    return true;
}
return false;
