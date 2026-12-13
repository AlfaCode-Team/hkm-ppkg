<?php

declare(strict_types=1);

namespace Composer\EventDispatcher;

interface EventSubscriberInterface
{
    /// Event name => handler, where a handler is a method name, or
    /// `[method, priority]`, or a list of either.
    public static function getSubscribedEvents();
}
