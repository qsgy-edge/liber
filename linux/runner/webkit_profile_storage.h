#ifndef RUNNER_WEBKIT_PROFILE_STORAGE_H_
#define RUNNER_WEBKIT_PROFILE_STORAGE_H_

#include <string>

// Qualifies this launch for the audited native WebKit writer topology.
bool QualifiedWebKitProfileRuntime();

// The caller owns and has revalidated the installation before either action.
// A missing retired directory is already reclaimed; unsafe paths are errors.
std::string OpenWebKitProfileDirectory(const std::string &root,
                                       const std::string &space,
                                       const std::string &profile);
bool ReclaimWebKitProfileDirectory(const std::string &root,
                                   const std::string &space,
                                   const std::string &profile);

#endif // RUNNER_WEBKIT_PROFILE_STORAGE_H_
