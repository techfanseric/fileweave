/*
 * Copyright (c) 2019 Hai Zhang <dreaming.in.code.zh@gmail.com>
 * All Rights Reserved.
 */

package me.zhanghai.android.files.viewer.image

import android.animation.ValueAnimator
import android.content.ComponentName
import android.content.Intent
import android.graphics.Color
import android.os.Bundle
import android.view.LayoutInflater
import android.view.Menu
import android.view.MenuInflater
import android.view.MenuItem
import android.view.View
import android.view.ViewGroup
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.doOnLayout
import androidx.core.view.doOnPreDraw
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.fragment.app.Fragment
import androidx.lifecycle.lifecycleScope
import androidx.viewpager2.widget.ViewPager2
import dev.chrisbanes.insetter.applySystemWindowInsetsToPadding
import java8.nio.file.Path
import java8.nio.file.attribute.BasicFileAttributes
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.parcelize.Parcelize
import kotlinx.parcelize.WriteWith
import me.zhanghai.android.files.R
import me.zhanghai.android.files.databinding.ImageViewerFragmentBinding
import me.zhanghai.android.files.file.fileProviderUri
import me.zhanghai.android.files.bridge.ShareToMacActivity
import me.zhanghai.android.files.file.loadFileItem
import me.zhanghai.android.files.file.FileItem
import me.zhanghai.android.files.provider.common.AndroidFileTypeDetector
import me.zhanghai.android.files.provider.common.delete
import me.zhanghai.android.files.provider.common.newDirectoryStream
import me.zhanghai.android.files.provider.common.readAttributes
import me.zhanghai.android.files.util.ParcelableArgs
import me.zhanghai.android.files.util.ParcelableListParceler
import me.zhanghai.android.files.util.ParcelableState
import me.zhanghai.android.files.util.args
import me.zhanghai.android.files.util.createSendImageIntent
import me.zhanghai.android.files.util.extraPath
import me.zhanghai.android.files.util.extraPathList
import me.zhanghai.android.files.util.finish
import me.zhanghai.android.files.util.getState
import me.zhanghai.android.files.util.putState
import me.zhanghai.android.files.util.putArgs
import me.zhanghai.android.files.util.showToast
import me.zhanghai.android.files.util.openFileInAnotherApp
import me.zhanghai.android.files.util.startActivitySafe
import me.zhanghai.android.files.util.withChooser
import java.io.IOException

class ImageViewerFragment : Fragment(), ConfirmDeleteDialogFragment.Listener {
    private val args by args<Args>()
    private val argsPaths by lazy { args.intent.extraPathList }

    private lateinit var paths: MutableList<Path>

    private lateinit var binding: ImageViewerFragmentBinding

    private var controlsVisible = false
    private var dragValue = 0f
    private var dragAnimation: ValueAnimator? = null
    private var propertyFile: FileItem? = null
    private var propertyJob: kotlinx.coroutines.Job? = null
    private lateinit var propertyBack: OnBackPressedCallback

    private lateinit var adapter: ImageViewerAdapter

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        paths = (savedInstanceState?.getState<State>()?.paths ?: argsPaths).toMutableList()

        setHasOptionsMenu(true)
    }

    override fun onCreateView(
        inflater: LayoutInflater,
        container: ViewGroup?,
        savedInstanceState: Bundle?
    ): View =
        ImageViewerFragmentBinding.inflate(inflater, container, false)
            .also { binding = it }
            .root

    override fun onActivityCreated(savedInstanceState: Bundle?) {
        super.onActivityCreated(savedInstanceState)

        if (paths.isEmpty()) {
            // TODO: Show a toast.
            finish()
            return
        }

        val activity = activity as AppCompatActivity
        activity.setSupportActionBar(binding.toolbar)
        activity.supportActionBar!!.setDisplayHomeAsUpEnabled(true)
        // Our app bar will draw the status bar background.
        activity.window.statusBarColor = Color.TRANSPARENT
        binding.appBarLayout.applySystemWindowInsetsToPadding(left = true, top = true, right = true)
        WindowCompat.setDecorFitsSystemWindows(activity.window, false)
        setControlsVisible(false)
        adapter = ImageViewerAdapter(viewLifecycleOwner, openExternally = { path ->
            requireActivity().openFileInAnotherApp(path.fileProviderUri, "image/*")
        }) {
            setControlsVisible(!controlsVisible)
        }.apply {
            replace(paths)
        }
        binding.viewPager.apply {
            // 1 is the default for the old androidx.viewpager.widget.ViewPager.
            offscreenPageLimit = 1
            adapter = this@ImageViewerFragment.adapter
            // ViewPager saves its position and will restore it later.
            setCurrentItem(args.position, false)
            // Keep the neighbouring page beside this one, including its touch bounds.
            registerOnPageChangeCallback(object : ViewPager2.OnPageChangeCallback() {
                override fun onPageSelected(position: Int) {
                    updateTitle()
                }
            })
        }
        binding.root.setBackgroundColor(Color.BLACK)
        binding.root.doOnLayout {
            binding.propertySheet.layoutParams = binding.propertySheet.layoutParams.apply {
                height = (it.height * .65f).toInt()
            }
        }
        propertyBack = object : OnBackPressedCallback(false) {
            override fun handleOnBackPressed() { settleDrag(0f) }
        }
        activity.onBackPressedDispatcher.addCallback(viewLifecycleOwner, propertyBack)
        binding.propertyScrim.setOnClickListener { settleDrag(0f) }
        binding.gestures.canSwipe = {
            !propertyBack.isEnabled && adapter.canSwipeVertically(binding.viewPager)
        }
        binding.gestures.onDrag = {
            dragAnimation?.cancel()
            updateDrag(it)
        }
        binding.gestures.onRelease = { distance, commit ->
            val destination = when {
                !commit -> 0f
                distance > 0 -> binding.root.height.toFloat()
                else -> -binding.root.height * .65f
            }
            settleDrag(destination)
        }
        if (savedInstanceState == null &&
            args.intent.getBooleanExtra(ImageViewerActivity.EXTRA_LOAD_SIBLINGS, false)) {
            loadSiblings()
        }
    }

    private fun ensureProperties() {
        val file = propertyFile ?: return
        val tag = "image-properties"
        if (file.path != currentPath || childFragmentManager.isStateSaved ||
            childFragmentManager.findFragmentByTag(tag) != null) return
        childFragmentManager.beginTransaction().add(binding.propertySheet.id,
            ImagePropertiesSheet().putArgs(ImagePropertiesSheet.Args(file)), tag).commitNow()
    }

    private fun updateDrag(value: Float) {
        dragValue = value
        val down = value.coerceAtLeast(0f)
        val progress = (down / (binding.root.height * .7f)).coerceIn(0f, 1f)
        binding.viewPager.translationY = down
        binding.viewPager.alpha = 1f - progress * .4f
        binding.root.background.alpha = ((1f - progress) * 255).toInt()
        binding.appBarLayout.alpha = 1f - progress
        val sheetHeight = (binding.root.height * .65f).coerceAtLeast(1f)
        val reveal = (-value).coerceIn(0f, sheetHeight)
        if (reveal > 0) ensureProperties()
        binding.propertySheet.visibility = if (reveal > 0) View.VISIBLE else View.GONE
        binding.propertySheet.translationY = sheetHeight - reveal
        binding.propertyScrim.visibility = if (reveal > 0) View.VISIBLE else View.GONE
        binding.propertyScrim.alpha = reveal / sheetHeight
    }

    private fun settleDrag(destination: Float) {
        dragAnimation?.cancel()
        propertyBack.isEnabled = destination < 0
        val duration = if (android.os.Build.VERSION.SDK_INT >= 26 &&
            !ValueAnimator.areAnimatorsEnabled()) 0L else if (destination > 0) 160L else 220L
        val animation = ValueAnimator.ofFloat(dragValue, destination).apply {
            this.duration = duration
            interpolator = android.view.animation.DecelerateInterpolator(2.5f)
            addUpdateListener { updateDrag(it.animatedValue as Float) }
            addListener(object : android.animation.AnimatorListenerAdapter() {
                private var cancelled = false
                override fun onAnimationCancel(animation: android.animation.Animator) { cancelled = true }
                override fun onAnimationEnd(animation: android.animation.Animator) {
                    if (!cancelled && destination > 0) {
                        finish()
                        requireActivity().overridePendingTransition(0, 0)
                    }
                }
            })
        }
        dragAnimation = animation
        animation.start()
    }

    override fun onStop() {
        dragAnimation?.cancel()
        if (::propertyBack.isInitialized && !requireActivity().isFinishing) {
            propertyBack.isEnabled = false
            updateDrag(0f)
        }
        super.onStop()
    }

    private fun setControlsVisible(visible: Boolean) {
        controlsVisible = visible
        binding.appBarLayout.visibility = if (visible) View.VISIBLE else View.INVISIBLE
        val window = requireActivity().window
        WindowCompat.getInsetsController(window, window.decorView).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            if (visible) show(WindowInsetsCompat.Type.systemBars())
            else hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    private fun loadSiblings() {
        val openedPath = currentPath
        val parent = openedPath.parent ?: return
        viewLifecycleOwner.lifecycleScope.launch {
            val siblings = try {
                withContext(Dispatchers.IO) {
                    parent.newDirectoryStream().use { entries ->
                        entries.filter { path ->
                            ensureActive()
                            try {
                                val attributes = path.readAttributes(BasicFileAttributes::class.java)
                                attributes.isRegularFile &&
                                    AndroidFileTypeDetector.getMimeType(path, attributes)
                                        .startsWith("image/")
                            } catch (_: IOException) {
                                false
                            }
                        }.sortedBy { it.fileName.toString().lowercase(java.util.Locale.ROOT) }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // A provider may allow reading the selected photo but not listing its parent.
                return@launch
            }
            if (openedPath !in paths || openedPath !in siblings) return@launch
            val selected = currentPath
            paths = siblings.toMutableList()
            adapter.replace(paths)
            binding.viewPager.setCurrentItem(paths.indexOf(selected).coerceAtLeast(0), false)
            updateTitle()
            binding.viewPager.doOnPreDraw { binding.viewPager.requestTransform() }
        }
    }

    override fun onViewStateRestored(savedInstanceState: Bundle?) {
        super.onViewStateRestored(savedInstanceState)

        if (paths.isEmpty()) {
            // We did finish the activity in onActivityCreated(), however we will still be called
            // here before the activity is actually finished.
            return
        }

        updateTitle()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)

        outState.putState(State(paths))
    }

    override fun onCreateOptionsMenu(menu: Menu, inflater: MenuInflater) {
        super.onCreateOptionsMenu(menu, inflater)

        inflater.inflate(R.menu.image_viewer, menu)
    }

    override fun onOptionsItemSelected(item: MenuItem): Boolean =
        when (item.itemId) {
            R.id.action_delete -> {
                confirmDelete()
                true
            }
            R.id.action_share -> {
                share()
                true
            }
            else -> super.onOptionsItemSelected(item)
        }

    private fun confirmDelete() {
        ConfirmDeleteDialogFragment.show(currentPath, this)
    }

    override fun delete(path: Path) {
        try {
            path.delete()
        } catch (e: IOException) {
            e.printStackTrace()
            showToast(e.toString())
            return
        }
        paths.removeAll(listOf(path))
        if (paths.isEmpty()) {
            finish()
            return
        }
        adapter.replace(paths)
        // ViewPager only asynchronously sets current item to 0, which isn't a desirable behavior
        // for us and will make updateTitle() crash for index out of bounds.
        if (binding.viewPager.currentItem > paths.lastIndex) {
            binding.viewPager.currentItem = paths.lastIndex
        }
        updateTitle()
        // Work around blank screen due to ViewPager2.PageTransformer not being called (and thus the
        // next item keeps its 0 alpha) when we have offscreenPageLimit = 1.
        binding.viewPager.doOnPreDraw { binding.viewPager.requestTransform() }
    }

    private fun updateTitle() {
        val path = currentPath
        propertyJob?.cancel()
        propertyFile = null
        childFragmentManager.findFragmentByTag("image-properties")?.let {
            childFragmentManager.beginTransaction().remove(it).commitNow()
        }
        propertyJob = viewLifecycleOwner.lifecycleScope.launch {
            val file = try {
                withContext(Dispatchers.IO) { path.loadFileItem() }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { return@launch }
            if (currentPath == path) {
                propertyFile = file
                if (dragValue < 0) ensureProperties()
            }
        }
        requireActivity().title = path.fileName.toString()
        val size = paths.size
        binding.toolbar.subtitle = if (size > 1) {
            getString(
                R.string.image_viewer_subtitle_format, binding.viewPager.currentItem + 1, size
            )
        } else {
            null
        }
    }

    private fun share() {
        val path = currentPath
        val intent = path.fileProviderUri.createSendImageIntent()
            .apply { extraPath = path }
            .withChooser()
            .putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS,
                arrayOf(ComponentName(requireContext(), ShareToMacActivity::class.java)))
        startActivitySafe(intent)
    }

    private val currentPath: Path
        get() = paths[binding.viewPager.currentItem]

    @Parcelize
    class Args(val intent: Intent, val position: Int) : ParcelableArgs

    @Parcelize
    private class State(val paths: @WriteWith<ParcelableListParceler> List<Path>) : ParcelableState
}
