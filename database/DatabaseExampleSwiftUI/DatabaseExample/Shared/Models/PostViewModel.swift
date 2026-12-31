//
//  Copyright (c) 2021 Google Inc.
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Combine
import FirebaseAuth
import FirebaseDatabase

class PostViewModel: ObservableObject, Identifiable {
  @Published var id: String
  @Published var uid: String
  @Published var author: String
  @Published var title: String
  @Published var body: String
  @Published var starCount: Int
  @Published var comments: [Comment] = []
  @Published var isStarred: Bool = false
  private var userIDsStarredBy: [String: Bool] {
    didSet {
      refreshIsStarred()
    }
  }

  // setup instance of FIRDatabaseReference for reading and writing data
  private var ref = Database.root
  // One handle per listener, so that each can be removed on its own. The row and the
  // detail view both watch `posts/<id>` for stars, since the row can disappear while the
  // detail view is showing. The comments listener watches `post-comments/<id>`.
  private var postHandle: DatabaseHandle?
  private var detailPostHandle: DatabaseHandle?
  private var commentsHandle: DatabaseHandle?

  init(id: String, uid: String, author: String, title: String, body: String) {
    self.id = id
    self.uid = uid
    self.author = author
    self.title = title
    self.body = body
    starCount = 0
    userIDsStarredBy = [:]
    refreshIsStarred()
  }

  init?(id: String, dict: [String: Any]) {
    guard let uid = dict["uid"] as? String else { return nil }
    guard let author = dict["author"] as? String else { return nil }
    guard let title = dict["title"] as? String else { return nil }
    guard let body = dict["body"] as? String else { return nil }
    let userIDsStarredBy = dict["userIDsStarredBy"] as? [String: Bool] ?? [:]
    let starCount = dict["starCount"] as? Int ?? 0

    self.id = id
    self.uid = uid
    self.author = author
    self.title = title
    self.body = body
    self.starCount = starCount
    self.userIDsStarredBy = userIDsStarredBy
    refreshIsStarred()
  }

  deinit {
    // The observer closures only hold `self` weakly, so deinit can run while a
    // listener is still registered. Detach them all so nothing outlives the view model.
    removeStarsObserver()
    removeDetailStarsObserver()
    removeCommentsObserver()
  }

  private func removeStarsObserver() {
    if let postHandle = postHandle {
      ref.child("posts").child(id).removeObserver(withHandle: postHandle)
      self.postHandle = nil
    }
  }

  private func removeDetailStarsObserver() {
    if let detailPostHandle = detailPostHandle {
      ref.child("posts").child(id).removeObserver(withHandle: detailPostHandle)
      self.detailPostHandle = nil
    }
  }

  private func removeCommentsObserver() {
    if let commentsHandle = commentsHandle {
      ref.child("post-comments").child(id).removeObserver(withHandle: commentsHandle)
      self.commentsHandle = nil
    }
  }

  private func refreshIsStarred() {
    isStarred = {
      if let uid = getCurrentUserID() {
        return userIDsStarredBy[uid] ?? false
      }
      return false
    }()
  }

  private func getCurrentUserID() -> String? {
    return Auth.auth().currentUser?.uid
  }

  func didTapSendButton(commentField: String) {
    if let userID = getCurrentUserID(),
      let userEmail = Auth.auth().currentUser?.email {
      let commentRef = ref.child("post-comments").child(id)
      guard let key = commentRef.childByAutoId().key else { return }
      let comment = ["uid": userID,
                     "author": userEmail,
                     "text": commentField]
      commentRef.child(key).setValue(comment)
    } else {
      print("Error sending comments.")
    }
  }

  private func fetchComments() {
    let commentRef = ref.child("post-comments").child(id)
    // onAppear can fire again without a matching onDisappear, so drop the
    // previous listener first to avoid stacking them up.
    removeCommentsObserver()
    commentsHandle = commentRef.observe(DataEventType.value, with: { [weak self] snapshot in
      guard let self = self else { return }
      guard let comments = snapshot.value as? [String: [String: Any]] else { return }
      let sortedComments = comments.sorted(by: { $0.key > $1.key })
      self.comments = sortedComments.compactMap { Comment(id: $0, dict: $1) }
    })
  }

  #if compiler(>=5.5) && canImport(_Concurrency)
    @available(iOS 15, tvOS 15, macOS 12, watchOS 8, *)
    func didTapStarButtonAsync() async {
      // updating firebase values
      let postListRef = ref.child("posts").child(id)
      incrementStars(for: postListRef)
      let (snapshot, _) = await postListRef.observeSingleEventAndPreviousSiblingKey(of: .value)
      guard let value = snapshot.value as? [String: Any] else { return }
      if let uid = value["uid"] as? String {
        let userPostRef = Database.database().reference()
          .child("user-posts")
          .child(uid)
          .child(id)
        incrementStars(for: userPostRef)
      }
    }
  #endif

  func didTapStarButton() {
    // updating firebase values
    let postListRef = ref.child("posts").child(id)
    incrementStars(for: postListRef)
    postListRef.observeSingleEvent(of: .value, with: { snapshot in
      guard let value = snapshot.value as? [String: Any] else { return }
      if let uid = value["uid"] as? String {
        let userPostRef = Database.database().reference()
          .child("user-posts")
          .child(uid)
          .child(self.id)
        self.incrementStars(for: userPostRef)
      }
    })
  }

  private func updateStars() {
    removeStarsObserver()
    postHandle = observeStars()
  }

  private func updateDetailStars() {
    removeDetailStarsObserver()
    detailPostHandle = observeStars()
  }

  private func observeStars() -> DatabaseHandle {
    let postListRef = ref.child("posts").child(id)
    return postListRef.observe(DataEventType.value, with: { [weak self] snapshot in
      guard let self = self else { return }
      guard let post = snapshot.value as? [String: AnyObject] else { return }
      self.starCount = post["starCount"] as? Int ?? 0
      self.userIDsStarredBy = post["userIDsStarredBy"] as? [String: Bool] ?? [:]
    })
  }

  private func incrementStars(for ref: DatabaseReference) {
    ref.runTransactionBlock({ (currentData: MutableData) -> TransactionResult in
      if var post = currentData.value as? [String: AnyObject],
        let uid = Auth.auth().currentUser?.uid {
        var userIDsStarredBy: [String: Bool]
        userIDsStarredBy = post["userIDsStarredBy"] as? [String: Bool] ?? [:]
        var starCount = post["starCount"] as? Int ?? 0
        if let _ = userIDsStarredBy[uid] {
          // Unstar the post and remove self from stars
          starCount -= 1
          userIDsStarredBy.removeValue(forKey: uid)
        } else {
          // Star the post and add self to stars
          starCount += 1
          userIDsStarredBy[uid] = true
        }
        post["starCount"] = starCount as AnyObject?
        post["userIDsStarredBy"] = userIDsStarredBy as AnyObject?

        // Set value and report transaction success
        currentData.value = post
        return TransactionResult.success(withValue: currentData)
      }
      return TransactionResult.success(withValue: currentData)
    }) { error, committed, snapshot in
      if let error = error {
        print(error.localizedDescription)
      }
    }
  }

  func onViewAppear() {
    updateStars()
  }

  // remove the row's stars listener when the post row disappears
  func onViewDisappear() {
    removeStarsObserver()
  }

  func onDetailViewAppear() {
    updateDetailStars()
    fetchComments()
  }

  // remove the detail view's listeners when it disappears
  func onDetailViewDisappear() {
    removeDetailStarsObserver()
    removeCommentsObserver()
  }
}
