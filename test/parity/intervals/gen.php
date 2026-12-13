<?php declare(strict_types=1);

/**
 * Generates test/parity/intervals/intervals_corpus.json by calling Composer's own
 * Composer\Semver\Intervals. Nothing here writes an expected answer by hand: every
 * value is the return value of Intervals::get(), Intervals::compactConstraint(),
 * Intervals::isSubsetOf() or Intervals::haveIntersections() on the trees that
 * VersionParser::parseConstraints() builds.
 *
 *   php gen.php <path-to-composer-autoload.php> <out.json>
 *
 * Inputs are a fixed atom list plus a linear-congruential combinator (not mt_rand,
 * whose stream is an implementation detail), so two runs against the same
 * composer/semver are byte-identical. A constraint Composer refuses is not a row:
 * it is counted on stderr, because refusal is the parser's concern, not this one's.
 */

require $argv[1];

use Composer\Semver\Constraint\Constraint;
use Composer\Semver\Constraint\MatchAllConstraint;
use Composer\Semver\Constraint\MatchNoneConstraint;
use Composer\Semver\Constraint\MultiConstraint;
use Composer\Semver\Intervals;
use Composer\Semver\VersionParser;

$vp = new VersionParser();

/** Rendering shared with the Zig side: a Constraint is "op version", a MultiConstraint "[a b]" or "[a || b]". */
$renderInterval = static function ($i): string {
    return '[' . (string) $i->getStart() . ', ' . (string) $i->getEnd() . ']';
};

$atoms = [
    '1.0', '1.0.0', '1.5', '1.5.0', '2.0', '2.0.0', '3.0', '0.1', '0.0.1', '1.2.3', '0.0.0', '0.2.3',
    '1.0.0-beta', '1.0.0-beta2', '1.0.0-RC1', '1.0.0-alpha1', '2.0.0-beta1', '1.0.0-patch1', '2.0.0-RC2',
    'dev-master', 'dev-foo', 'dev-1.0',
    '1.x-dev', '2.0.x-dev', '1.2.x-dev',
];
$ops = ['', '=', '==', '>=', '>', '<', '<=', '!=', '^', '~'];

$texts = [];
foreach ($atoms as $a) {
    foreach ($ops as $op) {
        if (($op === '^' || $op === '~') && str_starts_with($a, 'dev-')) {
            continue;
        }
        $texts[] = $op . $a;
    }
}
foreach (['1.*', '1.0.*', '1.2.*', '2.*', '*', 'x', '1.x', '1.*.*'] as $w) {
    $texts[] = $w;
}

$seed = 20260109;
$next = static function (int $n) use (&$seed): int {
    $seed = ($seed * 1103515245 + 12345) & 0x7fffffff;
    return $seed % $n;
};
$joiners = [' ', ',', ' || ', ' | '];
for ($k = 0; $k < 1400; $k++) {
    $pieces = 1 + $next(3);
    $text = '';
    for ($p = 0; $p < $pieces; $p++) {
        $atom = $atoms[$next(count($atoms))];
        $op = $ops[$next(count($ops))];
        if (($op === '^' || $op === '~') && str_starts_with($atom, 'dev-')) {
            $op = '';
        }
        if ($p > 0) {
            $text .= $joiners[$next(count($joiners))];
        }
        $text .= $op . $atom;
    }
    $texts[] = $text;
}
$texts = array_values(array_unique($texts));

$constraints = [];
$refused = 0;
foreach ($texts as $text) {
    try {
        $constraints[$text] = $vp->parseConstraints($text);
    } catch (\Throwable $e) {
        $refused++;
    }
}
fwrite(STDERR, sprintf("constraints: %d parsed, %d refused by Composer\n", count($constraints), $refused));

$get = [];
$compact = [];
foreach ($constraints as $text => $c) {
    $r = Intervals::get($c);
    $numeric = [];
    foreach ($r['numeric'] as $i) {
        $numeric[] = $renderInterval($i);
    }
    $names = [];
    foreach ($r['branches']['names'] as $k => $name) {
        $names[] = [$k, $name];
    }
    $get[] = [$text, $numeric, $r['branches']['exclude'], $names];

    try {
        $compact[] = [$text, (string) Intervals::compactConstraint($c)];
    } catch (\Throwable $e) {
        $compact[] = [$text, 'THROWS ' . get_class($e)];
    }
}

$matches = [];
$bounds = [];
foreach ($constraints as $text => $c) {
    $lo = $c->getLowerBound();
    $hi = $c->getUpperBound();
    $bounds[] = [$text, $lo->getVersion(), $lo->isInclusive(), $hi->getVersion(), $hi->isInclusive()];
}
$keys = array_keys($constraints);
$subset = [];
$intersects = [];
$pairs = [];
for ($k = 0; $k < 5000; $k++) {
    $pairs[] = [$keys[$next(count($keys))], $keys[$next(count($keys))]];
}
// Every pair of the single-atom forms, so the dense small cases are exhaustive.
$core = array_slice($keys, 0, min(count($keys), 80));
foreach ($core as $a) {
    foreach ($core as $b) {
        $pairs[] = [$a, $b];
    }
}
$seen = [];
foreach ($pairs as [$a, $b]) {
    if (isset($seen[$a . "\0" . $b])) {
        continue;
    }
    $seen[$a . "\0" . $b] = true;
    $subset[] = [$a, $b, Intervals::isSubsetOf($constraints[$a], $constraints[$b])];
    $intersects[] = [$a, $b, Intervals::haveIntersections($constraints[$a], $constraints[$b])];
    $matches[] = [$a, $b, $constraints[$a]->matches($constraints[$b])];
}

$out = [
    'generated_by' => 'test/parity/intervals/gen.php',
    'get' => $get,
    'compact' => $compact,
    'subset' => $subset,
    'intersects' => $intersects,
    'matches' => $matches,
    'bounds' => $bounds,
];
$json = json_encode($out, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR);
file_put_contents($argv[2], $json . "\n");
fwrite(STDERR, sprintf("rows: get=%d compact=%d subset=%d intersects=%d matches=%d bounds=%d\n", count($get), count($compact), count($subset), count($intersects), count($matches), count($bounds)));
