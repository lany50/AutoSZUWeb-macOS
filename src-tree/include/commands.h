#pragma once

#include "cli.h"

namespace Commands
{
    int Run(const Cli::Parsed& parsed);
    int ReportUsageError(bool json);
}
