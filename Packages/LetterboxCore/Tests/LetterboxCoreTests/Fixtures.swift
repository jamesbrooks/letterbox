enum Fixtures {
    static let metadataMessage = #"""
    {
      "id": "18c5a7e2b1f0d3a4",
      "threadId": "18c5a7e2b1f0d3a4",
      "labelIds": ["UNREAD", "IMPORTANT", "CATEGORY_PERSONAL", "INBOX"],
      "snippet": "Are you bringing the pavlova? It&#39;s &quot;tradition&quot; &amp; all",
      "payload": {
        "partId": "",
        "mimeType": "multipart/alternative",
        "filename": "",
        "headers": [
          {"name": "From", "value": "Priya Shah <priya@example.com>"},
          {"name": "To", "value": "james@home.example, Tom <tom@example.com>"},
          {"name": "Subject", "value": "Christmas lunch plans"},
          {"name": "Date", "value": "Sun, 14 Dec 2025 18:33:54 +1030"},
          {"name": "Message-ID", "value": "<CAF=abc@mail.gmail.com>"}
        ]
      },
      "sizeEstimate": 5532,
      "historyId": "1190",
      "internalDate": "1765701234567"
    }
    """#

    static let history = #"""
    {
      "history": [
        {"id": "1201", "messages": [{"id": "m9", "threadId": "t9"}],
         "messagesAdded": [{"message": {"id": "m9", "threadId": "t9", "labelIds": ["UNREAD", "INBOX"]}}]},
        {"id": "1203", "messages": [{"id": "m1", "threadId": "t1"}],
         "labelsRemoved": [{"message": {"id": "m1", "threadId": "t1", "labelIds": ["INBOX"]}, "labelIds": ["UNREAD"]}]},
        {"id": "1204", "messages": [{"id": "m3", "threadId": "t3"}],
         "messagesDeleted": [{"message": {"id": "m3", "threadId": "t3"}}]}
      ],
      "historyId": "1205"
    }
    """#

    static let fullMessage = #"""
    {
      "id": "m1", "threadId": "t1", "labelIds": ["INBOX"], "snippet": "Hi James", "internalDate": "1765701234567",
      "payload": {
        "partId": "", "mimeType": "multipart/mixed", "filename": "",
        "headers": [{"name": "Subject", "value": "Minutes"}],
        "body": {"size": 0},
        "parts": [
          {"partId": "0", "mimeType": "multipart/related", "filename": "", "headers": [], "body": {"size": 0},
           "parts": [
             {"partId": "0.0", "mimeType": "multipart/alternative", "filename": "", "body": {"size": 0},
              "parts": [
                {"partId": "0.0.0", "mimeType": "text/plain", "filename": "",
                 "headers": [{"name": "Content-Type", "value": "text/plain; charset=\"UTF-8\""}],
                 "body": {"size": 23, "data": "SGkgSmFtZXMsClNlZSBhdHRhY2hlZC4="}},
                {"partId": "0.0.1", "mimeType": "text/html", "filename": "",
                 "headers": [{"name": "Content-Type", "value": "text/html; charset=\"UTF-8\""}],
                 "body": {"size": 64, "data": "PHA-SGkgSmFtZXMsPC9wPjxwPlNlZSA8aW1nIHNyYz0iY2lkOmxvZ29AeCI-IGF0dGFjaGVkLjwvcD4="}}
              ]},
             {"partId": "1", "mimeType": "image/png", "filename": "logo.png",
              "headers": [{"name": "Content-Type", "value": "image/png"}, {"name": "Content-ID", "value": "<logo@x>"}, {"name": "Content-Disposition", "value": "inline; filename=\"logo.png\""}],
              "body": {"attachmentId": "ANGjdJ_logo", "size": 120}}
           ]},
          {"partId": "2", "mimeType": "application/pdf", "filename": "minutes.pdf",
           "headers": [{"name": "Content-Disposition", "value": "attachment; filename=\"minutes.pdf\""}],
           "body": {"attachmentId": "ANGjdJ_pdf", "size": 48211}}
        ]
      }
    }
    """#
}
