class User < ApplicationRecord
  include Discard::Model
  include UnreadIndicators
  include CohortGenderFiltering

  devise :invitable, :database_authenticatable,
         :recoverable, :rememberable, :validatable

  attr_accessor :current_password

  serialize :invited_cohort_ids, coder: JSON, type: Array

  audited except: [ :encrypted_password, :reset_password_token, :reset_password_sent_at,
                    :remember_created_at, :invitation_token, :invitation_sent_at,
                    :invitation_accepted_at, :invitation_created_at, :current_password,
                    :invited_cohort_ids, :bulk_invitation_id ]

  enum :role, { attendee: 0, admin: 1 }
  enum :dm_privacy, { nobody: 0, cohort_members: 1, everyone: 2 }, prefix: true
  enum :mention_privacy, { nobody: 0, groups_and_cohorts: 1, everywhere: 2 }, prefix: :mention_privacy
  enum :theme, { light: 0, dark: 1, system: 2 }, prefix: true
  enum :cohort_gender_privacy, { all_members: 0, women_only: 1, men_only: 2 }, prefix: true

  # Includes users who accepted an invitation OR were created manually (no invitation token or accepted_at)
  scope :active_users, -> { kept.where.not(invitation_accepted_at: nil).or(kept.where(invitation_token: nil, invitation_accepted_at: nil)) }
  scope :search_by_name, ->(query, exclude:) {
    active_users
      .with_attached_avatar
      .where.not(id: exclude.id)
      .where("name LIKE ?", "%#{sanitize_sql_like(query.strip)}%")
      .order(:name)
      .limit(10)
  }
  scope :mentionable_in, ->(context) {
    case context
    when :cohort, :group
      where(mention_privacy: [ :groups_and_cohorts, :everywhere ])
    when :feed, :dm
      where(mention_privacy: :everywhere)
    else
      none
    end
  }

  belongs_to :bulk_invitation, optional: true

  has_many :cohort_memberships, dependent: :destroy
  has_many :cohorts, -> { kept }, through: :cohort_memberships
  has_many :posts, dependent: :destroy
  has_many :post_comments, dependent: :destroy
  has_many :post_reads, dependent: :destroy
  has_many :created_cohorts, class_name: "Cohort", foreign_key: :created_by_id, dependent: :nullify, inverse_of: :creator
  has_many :faqs, foreign_key: :created_by_id, dependent: :nullify, inverse_of: :creator
  has_many :sent_bulk_invitations, class_name: "BulkInvitation", foreign_key: :invited_by_id, dependent: :destroy, inverse_of: :invited_by

  has_many :group_memberships, dependent: :destroy
  has_many :groups, -> { kept }, through: :group_memberships
  has_many :group_posts, dependent: :destroy
  has_many :group_post_comments, dependent: :destroy
  has_many :group_post_reads, dependent: :destroy
  has_many :created_groups, class_name: "Group", foreign_key: :created_by_id, dependent: :nullify, inverse_of: :creator

  has_many :feed_posts, dependent: :destroy
  has_many :feed_post_comments, dependent: :destroy
  has_many :feed_post_reads, dependent: :destroy

  has_many :push_subscriptions, dependent: :destroy
  has_many :api_tokens, dependent: :destroy
  has_many :conversation_participants, dependent: :destroy
  has_many :conversations, through: :conversation_participants
  has_many :sent_direct_messages, class_name: "DirectMessage", foreign_key: :sender_id, dependent: :destroy, inverse_of: :sender

  has_many :notifications, dependent: :destroy
  has_many :acted_notifications, class_name: "Notification", foreign_key: :actor_id, dependent: :destroy, inverse_of: :actor
  has_many :mentions, dependent: :destroy
  has_many :created_mentions, class_name: "Mention", foreign_key: :mentioner_id, dependent: :destroy, inverse_of: :mentioner
  has_many :reactions, dependent: :destroy
  has_many :help_requests, dependent: :destroy
  has_many :help_request_replies, dependent: :destroy

  has_many :user_blocks, foreign_key: :blocker_id, dependent: :destroy, inverse_of: :blocker
  has_many :blocked_users, through: :user_blocks, source: :blocked
  # Ensures UserBlock records are destroyed when this user is the blocked party (not just the blocker).
  has_many :blocked_by_blocks, class_name: "UserBlock", foreign_key: :blocked_id, dependent: :destroy, inverse_of: :blocked

  has_one_attached :avatar do |attachable|
    attachable.variant :display, resize_to_fill: [ 200, 200, { sharpen: true } ]
  end

  # A new password or a removal signs every app device out, the way Devise
  # ends browser sessions.
  after_update :revoke_api_tokens, if: :saved_change_to_encrypted_password?
  after_discard :revoke_api_tokens

  after_invitation_accepted :create_invited_cohort_memberships
  after_invitation_accepted :notify_admins_of_acceptance

  geocoded_by :full_location
  after_commit :enqueue_geocode, if: -> { saved_change_to_city? || saved_change_to_state? || saved_change_to_country? }

  validates :name, presence: true
  validate :acceptable_avatar

  def full_location
    [ city, state, country ].compact.join(", ")
  end

  def visible_location
    full_location if show_on_map
  end

  # True only when the avatar is attached AND its blob is persisted. After a
  # failed update the form re-renders with the just-uploaded (but unsaved)
  # avatar still attached in memory; generating a URL or variant for that new
  # blob raises "Cannot get a signed_id for a new record", so views must guard
  # avatar rendering with this rather than a bare `avatar.attached?`.
  def avatar_displayable?
    avatar.attached? && avatar.blob&.persisted?
  end

  def active_for_authentication?
    super && !discarded?
  end

  def inactive_message
    discarded? ? :account_removed : super
  end

  # Deliver Devise emails (invitation, password reset, etc.) asynchronously
  # so SMTP timeouts don't cause 500 errors during requests.
  def send_devise_notification(notification, *args)
    devise_mailer.send(notification, self, *args).deliver_later
  end

  def total_unread_count
    notifications.unread.count
  end

  def accepts_mentions_in?(context)
    return false if context.nil?

    case mention_privacy
    when "everywhere"
      true
    when "groups_and_cohorts"
      context.in?(%i[group cohort])
    when "nobody"
      false
    end
  end

  def email_enabled_for?(event_type)
    return false unless email_notifications_enabled?

    case event_type
    when "mention" then email_on_mention?
    when "direct_message" then email_on_direct_message?
    when "new_comment" then email_on_new_comment?
    when "new_post" then email_on_new_post?
    when "help_request_reply" then true
    else false
    end
  end

  # The group that sorts immediately after the given group in this user's
  # alphabetical list of groups, or nil if it sorts last.
  def group_following(group)
    groups.order(:name).where("name > ?", group.name).first
  end

  def blocks?(other_user)
    blocked_user_ids.include?(other_user.id)
  end

  def blocked_user_ids
    @blocked_user_ids ||= user_blocks.pluck(:blocked_id)
  end

  # Ids of users who have blocked this user.
  def blocked_by_user_ids
    @blocked_by_user_ids ||= blocked_by_blocks.pluck(:blocker_id)
  end

  # Ids of users whose content is hidden from this user, for any reason: a block
  # in either direction, or a cohort gender preference on either side. Every
  # content surface funnels through here (Blockable#visible_to and
  # .reject_hidden_from, UserPolicy::Scope, CreateNotificationJob, direct message
  # delivery, mention autocomplete and rendering), so a new hiding rule only has
  # to be added in one place.
  def hidden_content_user_ids
    @hidden_content_user_ids ||=
      (blocked_user_ids + blocked_by_user_ids + cohort_gender_hidden_user_ids).uniq
  end

  # True when none of the other user's content should reach this one.
  def hides_content_from?(other)
    hidden_content_user_ids.include?(other.id)
  end

  def accepts_direct_messages_from?(sender)
    return false if blocks?(sender) || sender.blocks?(self)
    return true if sender.admin?
    # Blocking overrides admins (above); the cohort gender filter never does.
    return false if hides_content_from?(sender)

    case dm_privacy
    when "everyone"
      true
    when "cohort_members"
      (cohort_ids & sender.cohort_ids).any?
    when "nobody"
      false
    end
  end

  # Self-service account deletion. Unlike an admin removal (a soft `discard`),
  # this erases the member: their posts, comments, photos, messages, reactions,
  # help requests and every audit row about or by them. Cohorts, groups and FAQs
  # they created belong to the community, so they pass to another admin.
  def destroy_account!
    transaction do
      User.admin.order(:id).lock.load
      reload
      successor = User.active_users.admin.where.not(id: id).order(:id).first
      if admin? && !successor
        raise ActiveRecord::RecordNotDestroyed.new("Another admin is required before this account can be deleted", self)
      end

      community_records = [ created_cohorts, created_groups, faqs ]
      if community_records.any?(&:exists?)
        raise ActiveRecord::RecordNotDestroyed.new("No other admin can take over this account's cohorts and groups", self) unless successor

        community_records.each { |records| records.update_all(created_by_id: successor.id) }
      end

      audits = Audited.audit_class
      membership_audits = {
        "CohortMembership" => cohort_memberships.ids,
        "GroupMembership" => group_memberships.ids
      }
      membership_audits.each do |type, ids|
        historical_ids = audits.where(auditable_type: type)
          .where(
            "CAST(json_extract(audited_changes, '$.user_id') AS INTEGER) = :id OR " \
              "CAST(json_extract(audited_changes, '$.user_id[0]') AS INTEGER) = :id OR " \
              "CAST(json_extract(audited_changes, '$.user_id[1]') AS INTEGER) = :id",
            id: id
          )
          .distinct.pluck(:auditable_id)
        membership_audits[type] = ids | historical_ids
      end

      User.where(invited_by_type: "User", invited_by_id: id)
        .update_all(invited_by_id: nil, invited_by_type: nil)

      destroy!

      audits.where(auditable_type: "User", auditable_id: id).delete_all
      audits.where(user_type: "User", user_id: id).delete_all
      membership_audits.each do |type, ids|
        audits.where(auditable_type: type, auditable_id: ids).delete_all
      end
    end
  end

  def remove_from_community!(by:)
    transaction do
      User.admin.order(:id).lock.load
      reload
      unless User.active_users.admin.where(id: by.id).exists?
        raise ActiveRecord::RecordNotDestroyed.new("An active admin is required to remove this account", self)
      end
      if admin? && User.active_users.where(id: id).exists? && !User.active_users.admin.where.not(id: id).exists?
        raise ActiveRecord::RecordNotDestroyed.new("The only active admin cannot be removed", self)
      end

      invitation_accepted_at.nil? ? destroy! : discard!
    end
  end

  def change_role!(new_role, by:)
    transaction do
      User.admin.order(:id).lock.load
      reload
      unless User.active_users.admin.where(id: by.id).exists?
        errors.add(:role, "can only be changed by an active admin")
        raise ActiveRecord::RecordInvalid, self
      end
      if admin? && User.active_users.where(id: id).exists? && new_role.to_sym != :admin && !User.active_users.admin.where.not(id: id).exists?
        errors.add(:role, "cannot remove the only active admin")
        raise ActiveRecord::RecordInvalid, self
      end

      update!(role: new_role)
    end
  end

  private

  def revoke_api_tokens
    api_tokens.delete_all
  end

  def create_invited_cohort_memberships
    return if invited_cohort_ids.blank?

    Cohort.kept.where(id: invited_cohort_ids).find_each do |cohort|
      cohort_memberships.create(cohort: cohort)
    end

    update_column(:invited_cohort_ids, nil)
  end

  def notify_admins_of_acceptance
    User.admin.where.not(id: id).pluck(:id).each do |admin_id|
      CreateNotificationJob.perform_later(
        user_id: admin_id,
        actor_id: id,
        event_type: "new_member",
        title: "New Member",
        body: "#{name} has joined the community",
        path: "/profiles/#{id}"
      )
    end
  end

  def enqueue_geocode
    GeocodeUserJob.perform_later(id)
  end

  def acceptable_avatar
    return unless avatar.attached?
    unless avatar.blob.content_type.in?(%w[image/jpeg image/png image/gif image/webp])
      errors.add(:avatar, "must be a JPEG, PNG, GIF, or WebP")
    end
    if avatar.blob.byte_size > 5.megabytes
      errors.add(:avatar, "must be less than 5MB")
    end
  end
end
