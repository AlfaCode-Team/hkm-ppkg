<?php
// Reads the LENIENT-* rows of constraint.zig's declared_satisfies table and writes one
// composer.json per row. The table is the source; nothing is copied by hand.
//
//   php gen.php <path/to/constraint.zig> <work-dir>
//
// Output: <work-dir>/rows.tsv, one line per row: index, tag, json-encoded constraint.
// Each row is then a directory <work-dir>/rowN/composer.json naming the constraint
// on acme/lib, with a version set so nothing else can refuse the project.

if ($argc !== 3) { fwrite(STDERR, "usage: gen.php <constraint.zig> <work-dir>\n"); exit(2); }
$src = file_get_contents($argv[1]);
if ($src === false) { fwrite(STDERR, "cannot read {$argv[1]}\n"); exit(2); }
$work = $argv[2];

$rows = [];
foreach (explode("\n", $src) as $line) {
    // A declared_satisfies row: `    .{ "<constraint>", "<TAG>-…" },`
    if (!str_starts_with($line, '    .{ "')) continue;
    if (!preg_match('/^    \.\{ "((?:[^"\\\\]|\\\\.)*)", "(LENIENT-[A-Z]+): /', $line, $m)) continue;
    $rows[] = [stripcslashes($m[1]), $m[2]];
}
if (count($rows) === 0) { fwrite(STDERR, "no LENIENT rows found: the table layout changed\n"); exit(3); }

$tsv = '';
foreach ($rows as $i => [$constraint, $tag]) {
    $dir = "$work/row$i";
    @mkdir($dir, 0777, true);
    $json = json_encode(
        ['name' => 'acme/app', 'version' => '1.0.0', 'require' => ['acme/lib' => $constraint]],
        JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE
    );
    file_put_contents("$dir/composer.json", $json . "\n");
    $tsv .= $i . "\t" . $tag . "\t" . json_encode($constraint) . "\n";
}
file_put_contents("$work/rows.tsv", $tsv);
echo count($rows) . "\n";
