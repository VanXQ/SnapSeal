#include "SnapSealVersion.h"

#ifndef GIT_DESC
#define GIT_DESC "dev"
#endif

const char * _Nonnull snapseal_git_desc(void) {
    return GIT_DESC;
}
