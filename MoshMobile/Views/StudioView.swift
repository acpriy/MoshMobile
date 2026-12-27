import SwiftUI

/// Edits / CapCut-style Projects home screen for Mosh Studio.
/// Tap "New Project" or any existing project to open its multi-clip datamosh timeline.
struct StudioView: View {
    @State private var projects: [MoshProject] = ProjectStore.load()
    @State private var navigationPath: [UUID] = []

    private let accent = Color(red: 1.0, green: 0.25, blue: 0.55)
    private let cyanAccent = Color(red: 0.2, green: 0.85, blue: 1.0)

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    newProjectCard

                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("Projects")
                                .font(.title3.weight(.bold))
                            Spacer()
                            if !projects.isEmpty {
                                Text("\(projects.count)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if projects.isEmpty {
                            emptyProjectsState
                        } else {
                            LazyVStack(spacing: 14) {
                                ForEach(projects) { project in
                                    projectRow(project)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 20)
            }
            .background(Color(white: 0.05).ignoresSafeArea())
            .navigationTitle("Studio")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(for: UUID.self) { projectID in
                if projects.contains(where: { $0.id == projectID }) {
                    ProjectEditorView(project: binding(for: projectID))
                }
            }
            .onChange(of: projects.map(\.updatedAt)) { _, _ in
                ProjectStore.save(projects)
            }
        }
    }

    private func binding(for projectID: UUID) -> Binding<MoshProject> {
        Binding(
            get: {
                projects.first(where: { $0.id == projectID }) ?? MoshProject(id: projectID, name: "Project")
            },
            set: { updated in
                if let idx = projects.firstIndex(where: { $0.id == projectID }) {
                    projects[idx] = updated
                }
            }
        )
    }

    // MARK: - New Project Hero Button

    private var newProjectCard: some View {
        Button {
            createNewProject()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.22))
                        .frame(width: 48, height: 48)
                    Image(systemName: "plus")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("New Project")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                    Text("Add multiple clips and stack datamosh effects")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(18)
            .background(
                LinearGradient(
                    colors: [accent, Color(red: 0.68, green: 0.18, blue: 1.0)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Empty State

    private var emptyProjectsState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text("No projects yet")
                .font(.headline)
            Text("Tap New Project above to open a timeline and start combining clips with Glide, Stretch, and mosh cuts.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - Project Row Card

    private func projectRow(_ project: MoshProject) -> some View {
        Button {
            navigationPath.append(project.id)
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    if let poster = project.poster {
                        Image(uiImage: poster)
                            .resizable()
                            .scaledToFill()
                    } else {
                        LinearGradient(
                            colors: [accent.opacity(0.35), cyanAccent.opacity(0.25)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Image(systemName: "film")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .frame(width: 68, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 5) {
                    Text(project.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        Text("\(project.timeline.count) clips")
                        Text("•")
                        Text(project.preset.name)
                        Text("•")
                        Text(project.totalDurationString)
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                    Text(project.updatedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.8))
                }

                Spacer()

                Menu {
                    Button {
                        duplicateProject(project)
                    } label: {
                        Label("Duplicate", systemImage: "plus.square.on.square")
                    }
                    Button(role: .destructive) {
                        projects.removeAll { $0.id == project.id }
                        ProjectStore.save(projects)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func createNewProject() {
        let project = MoshProject(name: "Project \(projects.count + 1)")
        projects.insert(project, at: 0)
        ProjectStore.save(projects)
        navigationPath.append(project.id)
    }

    private func duplicateProject(_ project: MoshProject) {
        let copy = MoshProject(
            name: "\(project.name) Copy",
            preset: project.preset,
            medias: project.medias,
            timeline: project.timeline,
            updatedAt: Date()
        )
        projects.insert(copy, at: 0)
        ProjectStore.save(projects)
    }
}
