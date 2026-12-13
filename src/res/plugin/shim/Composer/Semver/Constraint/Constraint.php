<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

use Ppkg\Bridge;

/// A single comparison, e.g. `>= 1.2.0`.
///
/// Operator names and constants are composer/semver's; the MATCHING is ppkg's.
class Constraint extends PpkgConstraint
{
    public const OP_EQ = 0;
    public const OP_LT = 1;
    public const OP_LE = 2;
    public const OP_GT = 3;
    public const OP_GE = 4;
    public const OP_NE = 5;

    public const STR_OP_EQ = '==';
    public const STR_OP_EQ_ALT = '=';
    public const STR_OP_LT = '<';
    public const STR_OP_LE = '<=';
    public const STR_OP_GT = '>';
    public const STR_OP_GE = '>=';
    public const STR_OP_NE = '!=';
    public const STR_OP_NE_ALT = '<>';

    /** @var array<string, int> */
    private static array $transOpStr = [
        '==' => self::OP_EQ,
        '=' => self::OP_EQ,
        '<' => self::OP_LT,
        '<=' => self::OP_LE,
        '>' => self::OP_GT,
        '>=' => self::OP_GE,
        '!=' => self::OP_NE,
        '<>' => self::OP_NE,
    ];

    private string $operator;
    private string $version;

    public function __construct($operator, $version)
    {
        if (!isset(self::$transOpStr[$operator])) {
            throw new \InvalidArgumentException(sprintf(
                'Invalid operator "%s" given, expected one of: %s',
                $operator,
                implode(', ', self::getSupportedOperators())
            ));
        }
        $this->operator = (string) $operator;
        $this->version = (string) $version;
        $this->prettyString = $this->operator . ' ' . $this->version;
        $this->handle = (int) Bridge::get()->call('semver.parse', [
            'text' => $this->operator . $this->version,
        ]);
    }

    public function getOperator(): string
    {
        return $this->operator;
    }

    public function getVersion(): string
    {
        return $this->version;
    }

    public static function getSupportedOperators(): array
    {
        return array_keys(self::$transOpStr);
    }

    public static function getOperatorConstant($operator): int
    {
        return self::$transOpStr[$operator];
    }
}
