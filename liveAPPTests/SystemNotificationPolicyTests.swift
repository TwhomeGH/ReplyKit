import Testing
@testable import liveAPP

struct SystemNotificationPolicyTests {
    @Test func testMessagesNeverPostSystemNotifications() {
        #expect(SystemNotificationPolicy.shouldPost(isNotifyEnabled: true, isTest: true) == false)
        #expect(SystemNotificationPolicy.shouldPost(isNotifyEnabled: false, isTest: true) == false)
    }

    @Test func normalMessagesFollowNotificationSetting() {
        #expect(SystemNotificationPolicy.shouldPost(isNotifyEnabled: true, isTest: false))
        #expect(SystemNotificationPolicy.shouldPost(isNotifyEnabled: false, isTest: false) == false)
    }
}
