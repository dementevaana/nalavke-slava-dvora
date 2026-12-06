# name: nalavke-slava-dvora
# about: Рейтинги Слава двора за скользящие 7 дней и создание/редактирование улиц участниками
# version: 0.5
# authors: NaLavke
# url: https://github.com
after_initialize do
  register_category_custom_field_type("nl_owner_id", :integer)
  register_category_custom_field_type("nl_adult", :boolean)
  register_category_custom_field_type("nl_topic", :string)
  register_preloaded_category_custom_fields("nl_owner_id")
  register_preloaded_category_custom_fields("nl_topic")
  register_preloaded_category_custom_fields("nl_adult")

  class ::SlavaDvoraController < ::ApplicationController
    def index
      render_json_dump(
        created_topics: top(4),
        replies: top(5),
        likes_received: top(2),
        likes_given: top(1),
      )
    end

    private

    def top(action_type)
      rows = DB.query(<<~SQL, action_type: action_type)
        SELECT u.username, u.uploaded_avatar_id, COUNT(*) AS cnt
        FROM user_actions ua
        JOIN users u ON u.id = ua.user_id
        JOIN topics t ON t.id = ua.target_topic_id
        JOIN categories c ON c.id = t.category_id
        WHERE ua.action_type = :action_type
          AND ua.created_at > now() - interval '7 days'
          AND u.id > 0
          AND NOT u.admin
          AND NOT u.moderator
          AND t.deleted_at IS NULL
          AND t.archetype = 'regular'
          AND NOT c.read_restricted
        GROUP BY u.id
        ORDER BY cnt DESC, u.username
        LIMIT 5
      SQL
      rows.map do |r|
        {
          username: r.username,
          count: r.cnt,
          avatar_template: User.avatar_template(r.username, r.uploaded_avatar_id),
        }
      end
    end
  end

  class ::NalavkeStreetsController < ::ApplicationController
    before_action :ensure_logged_in
    MIN_TRUST_LEVEL = 1

    ALLOWED_TOPICS = [
      "Бизнес и финансы", "Дом и сад", "Еда и напитки", "Здоровье", "Семья и дети",
      "Отношения", "Красота и мода", "Путешествия", "Хобби", "Работа и карьера",
      "Животные", "Разное", "Наука", "Музыка", "Спорт", "Новости и политика",
      "Транспорт", "Искусство",
    ].freeze

    def create
      if current_user.trust_level < MIN_TRUST_LEVEL && !current_user.staff?
        return render_json_error("Улицы можно создавать после первых шагов на сайте.", status: 403)
      end

      name = params[:name].to_s.strip
      description = params[:description].to_s.strip
      topic = params[:topic].to_s.strip

      if !current_user.staff? && !ALLOWED_TOPICS.include?(topic)
        return render_json_error("Выберите тему из списка.", status: 422)
      end

      unless params[:agree].to_s == "true"
        return render_json_error("Нужно согласиться с правилами.", status: 422)
      end

      unless name.length.between?(3, 40)
        return render_json_error("Название улицы: от 3 до 40 символов.", status: 422)
      end

      if description.length > 300
        return render_json_error("Описание: не больше 300 символов.", status: 422)
      end

      RateLimiter.new(current_user, "nl-create-street", 5, 1.day).performed! unless current_user.staff?

      attrs = { name: name }
      attrs[:description] = description if description.present?
      category = CategoryCreator.create(Guardian.new(Discourse.system_user), attrs)

      if category.persisted?
        category.custom_fields["nl_owner_id"] = current_user.id
        category.custom_fields["nl_adult"] = params[:adult].to_s == "true"
        category.custom_fields["nl_topic"] = topic[0, 60]
        category.save_custom_fields
        Site.clear_cache
        render_json_dump(id: category.id, slug: category.slug, url: "/c/#{category.slug}/#{category.id}")
      else
        render_json_error(category)
      end
    end

    def update
      category = Category.find_by(id: params[:id].to_i)
      raise Discourse::NotFound unless category

      owner_id = category.custom_fields["nl_owner_id"].to_i
      unless current_user.staff? || (owner_id > 0 && owner_id == current_user.id)
        return render_json_error("Редактировать улицу может только её создатель или администратор.", status: 403)
      end

      name = params[:name].to_s.strip
      description = params[:description].to_s.strip
      topic = params[:topic].to_s.strip

      unless name.length.between?(3, 40)
        return render_json_error("Название улицы: от 3 до 40 символов.", status: 422)
      end

      if description.length > 300
        return render_json_error("Описание: не больше 300 символов.", status: 422)
      end

      if topic.present? && !current_user.staff? && !ALLOWED_TOPICS.include?(topic)
        return render_json_error("Выберите тему из списка.", status: 422)
      end

      category.name = name
      category.description = description
      if params[:remove_logo].to_s == "true"
        category.uploaded_logo_id = nil
      else
        logo_id = params[:logo_id].to_i
        if logo_id > 0 && Upload.exists?(id: logo_id, user_id: current_user.id)
          category.uploaded_logo_id = logo_id
        end
      end

      if params[:remove_background].to_s == "true"
        category.uploaded_background_id = nil
      else
        bg_id = params[:background_id].to_i
        if bg_id > 0 && Upload.exists?(id: bg_id, user_id: current_user.id)
          category.uploaded_background_id = bg_id
        end
      end

      color = params[:color].to_s.delete("#")
      category.color = color.downcase if color.match?(/\A[0-9a-fA-F]{6}\z/)
      if category.save
        category.custom_fields["nl_adult"] = params[:adult].to_s == "true"
        category.custom_fields["nl_topic"] = topic[0, 60] if topic.present?
        category.save_custom_fields
        Site.clear_cache
        render_json_dump(
          id: category.id,
          name: category.name,
          description: category.description.to_s,
          slug: category.slug,
          url: "/c/#{category.slug}/#{category.id}",
        )
      else
        render_json_error(category)
      end
    end
  end

  class ::NalavkeProfileController < ::ApplicationController
    before_action :ensure_logged_in

    def streets
      user = User.find_by(username_lower: params[:username].to_s.downcase)
      raise Discourse::NotFound unless user

      rows = DB.query(<<~SQL, uid: user.id)
        SELECT c.id, c.name, c.slug, COUNT(*) AS cnt
        FROM topics t
        JOIN categories c ON c.id = t.category_id
        WHERE t.user_id = :uid
          AND t.deleted_at IS NULL
          AND t.archetype = 'regular'
          AND NOT c.read_restricted
        GROUP BY c.id, c.name, c.slug
        ORDER BY cnt DESC, c.name
      SQL
      render_json_dump(
        streets: rows.map { |r| { id: r.id, name: r.name, slug: r.slug, count: r.cnt } },
      )
    end
  end

  class ::NalavkeHiddenController < ::ApplicationController
    def count
      topic = Topic.find_by(id: params[:id].to_i)
      raise Discourse::NotFound unless topic && guardian.can_see?(topic)

      n =
        if guardian.can_see_whispers?
          0
        else
          Post.where(topic_id: topic.id, post_type: Post.types[:whisper], deleted_at: nil).count
        end
      render_json_dump(count: n)
    end
  end

  Discourse::Application.routes.append do
    get "/slava-dvora" => "slava_dvora#index", defaults: { format: :json }
    post "/nalavke/streets" => "nalavke_streets#create", defaults: { format: :json }
    patch "/nalavke/streets/:id" => "nalavke_streets#update", defaults: { format: :json }
    get "/nalavke/profile/:username/streets" => "nalavke_profile#streets", defaults: { format: :json }
    get "/nalavke/topics/:id/hidden" => "nalavke_hidden#count", defaults: { format: :json }
  end
end
