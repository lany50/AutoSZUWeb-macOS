#pragma once

#include "verified_auth.h"

namespace Monitor
{
    // Merge the saved-credential CLI's result into the resident's own clock.
    // Only a real login can release a credential rejection. A handset login,
    // a proxy returning 204, and a changed utun number do not verify a password.
    struct DormitoryRetry
    {
        Auth::RetryPolicy policy;
        std::string detail;
        std::string revision;

        void Sync(const Auth::DormitoryGuard& receipt, long long now)
        {
            using Auth::Failure;
            if (receipt.revision.empty()) return;
            const bool changed = revision != receipt.revision;
            revision = receipt.revision;
            const bool accountBlocked = policy.failure == Failure::Credentials ||
                                        policy.failure == Failure::AccountRestricted;
            if (receipt.accepted)
            {
                // A pending external verification after login still owns its
                // transport delay. Don't keep replaying an old acceptance.
                if (changed && (policy.blocked || policy.failure == Failure::Server))
                {
                    policy.Reset();
                    detail.clear();
                }
                if (receipt.retryAfter > 0 && !policy.blocked &&
                    policy.nextAttempt < now + receipt.retryAfter)
                {
                    policy.failure = Failure::Transport;
                    policy.nextAttempt = now + receipt.retryAfter;
                    detail = "宿舍门户已接受认证，正在复查连接";
                }
            }
            else if (receipt.failure == Failure::Credentials || receipt.failure == Failure::AccountRestricted)
            {
                if (policy.failure != receipt.failure)
                {
                    policy.Fail(receipt.failure, now);
                    detail = std::string("上次宿舍认证未通过，") + Auth::FailureName(receipt.failure);
                }
            }
            else if (receipt.failure == Failure::Server && receipt.retryAfter > 0 && !accountBlocked)
            {
                if (policy.failure != Failure::Server)
                {
                    policy.Fail(Failure::Server, now);
                    policy.nextAttempt = now + receipt.retryAfter;
                    detail = "宿舍认证服务暂时不可用，正在等待重试";
                }
                else if (changed)
                    policy.nextAttempt = std::max(policy.nextAttempt, now + receipt.retryAfter);
            }
        }
    };
}
