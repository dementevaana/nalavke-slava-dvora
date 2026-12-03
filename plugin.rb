# name: nalavke-slava-dvora
# about: Рейтинги Слава двора за скользящие 7 дней, создание улиц и поиск GIF через ВК
# version: 0.4
# authors: NaLavke
# url: https://github.com

after_initialize do
  register_category_custom_field_type("nl_owner_id", :integer)
  register_category_custom_field_type("nl_adult", :boolean)
  register_category_custom_field_type("nl_topic", :string)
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

    def create
      if current_user.trust_level < MIN_TRUST_LEVEL && !current_user.staff?
        return render_json_error("Улицы можно создавать после первых шагов на сайте.", status: 403)
      end

      name = params[:name].to_s.strip
      description = params[:description].to_s.strip
      topic = params[:topic].to_s.strip
      allowed_topics = [
        "Бизнес и финансы", "Дом и сад", "Еда и напитки", "Здоровье", "Семья и дети",
        "Отношения", "Красота и мода", "Путешествия", "Хобби", "Работа и карьера",
        "Животные", "Разное", "Наука", "Музыка", "Спорт", "Новости и политика",
        "Транспорт", "Искусство",
      ]

      if !current_user.staff? && !allowed_topics.include?(topic)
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

  class ::NalavkeGifsController < ::ApplicationController
    before_action :ensure_logged_in

    def search
      token = ENV["DISCOURSE_VK_SERVICE_KEY"].to_s.strip
      return render_json_dump(gifs: []) if token.blank?

      q = params[:q].to_s.strip
      q = "привет" if q.blank?

      cache_key = "nl_vk_gifs_#{Digest::SHA1.hexdigest(q.downcase)}"
      gifs = Discourse.cache.fetch(cache_key, expires_in: 1.hour) do
        uri = URI("https://vk.com")
        uri.query = URI.encode_www_form(
          q: q,
          count: 24,
          access_token: token,
          v: "5.199",
        )
        res = Net::HTTP.get_response(uri)
        data = JSON.parse(res.body) rescue {}
        items = data.dig("response", "items") || []
        items.select { |it| it["ext"].to_s.downcase == "gif" && it["url"].present? }.first(18).map do |it|
          preview = it.dig("preview", "photo", "sizes")&.last&.dig("src") || it["url"]
          {
            id: it["id"],
            title: it["title"].to_s.sub(/\.gif$/i, ""),
            preview: preview,
            url: it["url"],
          }
        end
      end

      render_json_dump(gifs: gifs)
    end

    def import
      url = params[:url].to_s.strip
      return render_json_error("Некорректная ссылка", status: 422) unless url.start_with?("https://")

      file = FileHelper.download(
        url,
        max_file_size: 10.megabytes,
        tmp_file_name: "nl-vk-gif.gif",
        follow_redirect: true,
      )
      return render_json_error("Не удалось скачать GIF", status: 422) unless file

      upload = UploadCreator.new(file, "reaction.gif").create_for(current_user.id)
      file.close! if file.respond_to?(:close!)

      if upload.persisted?
        render_json_dump(short_url: upload.short_url, url: upload.url)
      else
        render_json_error(upload.errors.full_messages.first || "Ошибка сохранения GIF", status: 422)
      end
    end
  end

  Discourse::Application.routes.append do
    get "/slava-dvora" => "slava_dvora#index", defaults: { format: :json }
    post "/nalavke/streets" => "nalavke_streets#create", defaults: { format: :json }
    get "/nalavke/profile/:username/streets" => "nalavke_profile#streets", defaults: { format: :json }
    get "/nalavke/topics/:id/hidden" => "nalavke_hidden#count", defaults: { format: :json }
    get "/nalavke/gifs" => "nalavke_gifs#search", defaults: { format: :json }
    post "/nalavke/gifs/import" => "nalavke_gifs#import", defaults: { format: :json }
  end
end
